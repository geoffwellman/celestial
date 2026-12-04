# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/registry.sh"
source "$CEL_ROOT/lib/gc.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

cmd_gc() { "$CEL_ROOT/bin/cel" gc "$@"; }

# Real linked worktrees, driven through `cel gc` as a user runs it: herdr, gh
# and the destructive `git worktree remove` are executables first on PATH
# ($T/stub), their state passed through exported variables, so they reach the
# runtime and its bridge shell alike. A claimed deletion is observed even
# though no fixture is removed. GC_GIT is the real git.
_gc_managed_fixture() {
  T="$(mktemp -d)"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" XDG_STATE_HOME="$T/state" XDG_DATA_HOME="$T/data"
  rt_fixture_install
  GC_WS="$T/workspace"; GC_WT="$HOME/.herdr/worktrees/widget/task"
  mkdir -p "$GC_WS/.cel" "$T/repo" "$(dirname "$GC_WT")" "$T/stub"
  git -C "$T/repo" init -q
  git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$T/repo" update-ref refs/remotes/origin/main HEAD
  git -C "$T/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$T/repo" worktree add -q -b task "$GC_WT"
  registry_add demo "$GC_WS" ""
  GC_GIT="$(command -v git)"
  export GC_PR=MERGED GC_STATUS=idle GC_DISCOVERY_FAIL="" GC_AGENTS='{"result":{"agents":[]}}' \
    GC_PID=0 GC_SINK="$T/sink" GC_WT GC_GIT
  : > "$GC_SINK"
  cat > "$T/stub/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") [ "$GC_DISCOVERY_FAIL" != workspace ] || exit 1
    printf '{"result":{"workspaces":[{"workspace_id":"w1"}]}}';;
  "pane list") [ "$GC_DISCOVERY_FAIL" != pane ] || exit 1
    jq -n --arg w "$GC_WT" --arg s "$GC_STATUS" '{result:{panes:[{pane_id:"w1:p1",cwd:$w,agent_status:$s}]}}';;
  "pane process-info")
    jq -n --argjson pid "${GC_PID:-0}" --argjson shell "$$" \
      '{result:{process_info:{pane_id:"w1:p1",shell_pid:$shell,foreground_process_group_id:$pid,foreground_processes:[{pid:$pid}]}}}';;
  "agent list") [ "$GC_DISCOVERY_FAIL" != agent ] || exit 1
    printf '%s' "$GC_AGENTS";;
  "worktree remove") printf 'herdr remove\n' >> "$GC_SINK";;
  *) exit 1;;
esac
SH
  # GC_MERGED_HEAD: the head the forge says the PR merged at.
  cat > "$T/stub/gh" <<'SH'
#!/usr/bin/env bash
[ "$GC_PR" != UNKNOWN ] || exit 1
case "$1 $2" in
  "pr list")
    if [ "$GC_PR" = NONE ]; then printf '[]'; else
      jq -n --arg s "$GC_PR" '[{state:$s,updatedAt:"2026-01-01T00:00:00Z"}]'
    fi;;
  "pr view")
    if [ "$3" = --json ] && [ "$4" = state ]; then
      [ "$GC_PR" != NONE ] || exit 1
      printf '%s' "$GC_PR"
    else
      jq -n --arg s "$GC_PR" --arg h "${GC_MERGED_HEAD:-not-the-local-head}" '{state:$s,headRefOid:$h}'
    fi;;
  *) exit 1;;
esac
SH
  cat > "$T/stub/git" <<'SH'
#!/usr/bin/env bash
case " $* " in *" worktree remove "*) printf 'git remove\n' >> "$GC_SINK"; exit 0;; esac
exec "$GC_GIT" "$@"
SH
  chmod +x "$T/stub/herdr" "$T/stub/gh" "$T/stub/git"
  export PATH="$T/stub:$PATH"
}

test_gc_removes_only_proven_settled_clean_worktrees() {
  _gc_managed_fixture
  cmd_gc >/dev/null
  assert_eq "$(cat "$GC_SINK")" "herdr remove"
  rm -rf "$T"
}

# A WORKTREE WITH NO PR goes only when it is landed clean: BOTH its HEAD
# already in origin's default AND nothing uncommitted - either alone is
# potential work loss.
test_gc_removes_a_no_pr_worktree_whose_head_is_landed_and_tree_clean() {
  _gc_managed_fixture
  GC_PR=NONE
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_SINK")" "herdr remove" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_gc_keeps_a_no_pr_worktree_with_unique_commits() {
  _gc_managed_fixture
  GC_PR=NONE
  git -C "$GC_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m extra
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_SINK")" "" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "1 unlanded" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_gc_keeps_a_no_pr_worktree_with_a_dirty_tree() {
  _gc_managed_fixture
  GC_PR=NONE
  printf 'x' > "$GC_WT/uncommitted.txt"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_SINK")" "" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "1 unlanded" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A SOLO AGENT'S OWN WORKTREES (<ws>/.cel/solo/<product>/<branch>) go when
# their PR merged or closed and nothing is unsaved; a clean one with no PR
# yet is kept - it may have just been made.
_gc_solo_fixture() {
  _gc_managed_fixture
  "$GC_GIT" -C "$T/repo" worktree remove "$GC_WT"   # only the solo worktree is in play
  cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$GC_WS/"
  sed -i 's/^    workers: 2$/    workers: 2\n    mode: solo/' "$GC_WS/workspace.yaml"
  export GC_SOLO="$GC_WS/.cel/solo/bundle/feat"
  mkdir -p "$(dirname "$GC_SOLO")"
  git -C "$T/repo" worktree add -q -b feat "$GC_SOLO"
  cat > "$T/stub/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[]}}';;
  "pane list") printf '{"result":{"panes":[]}}';;
  "agent list") printf '%s' "$GC_AGENTS";;
  "worktree remove") printf 'herdr remove\n' >> "$GC_SINK";;
  *) exit 1;;
esac
SH
  # A solo worktree's PR speaks for it only at its exact head (GC_PR_HEAD,
  # default: the worktree's own HEAD). GC_LATE, when set, names a file: the
  # first PR lookup - after cel gc has read the process table - starts a
  # process in the worktree and records its pid there.
  cat > "$T/stub/gh" <<'SH'
#!/usr/bin/env bash
[ "$GC_PR" != UNKNOWN ] || exit 1
h="${GC_PR_HEAD:-$(git -C "$GC_SOLO" rev-parse HEAD)}"
if [ -n "${GC_LATE:-}" ] && [ ! -e "$GC_LATE" ]; then
  ( cd "$GC_SOLO" && exec sleep 30 ) </dev/null >/dev/null 2>&1 &
  printf '%s\n' "$!" > "$GC_LATE"
  for _ in $(seq 200); do [ "$(readlink "/proc/$!/cwd")" = "$GC_SOLO" ] && break; sleep 0.01; done
fi
case "$1 $2" in
  "pr list")
    if [ "$GC_PR" = NONE ]; then printf '[]'; else
      jq -n --arg s "$GC_PR" --arg h "$h" '[{state:$s,headRefOid:$h,updatedAt:"2026-01-01T00:00:00Z"}]'
    fi;;
  "pr view") jq -n --arg s "$GC_PR" --arg h "$h" '{state:$s,headRefOid:$h}';;
  *) exit 1;;
esac
SH
}
# The deletion gate reads every process of this uid on the box: one whose cwd
# is unreadable and is neither a known system process nor Samba keeps every
# worktree, so this passes only where nothing like that runs.
test_gc_removes_a_merged_clean_solo_worktree() {
  _gc_solo_fixture
  local out="$T/gc.out"
  GC_PR=MERGED cmd_gc >"$out" 2>&1
  [ "$(cat "$GC_SINK")" = "git remove" ] || {
    echo "expected the merged solo worktree removed; sink: '$(cat "$GC_SINK")'; gc said:"
    cat "$out"; return 1
  }
  rm -rf "$T"
}
test_gc_keeps_a_solo_worktree_with_no_pr_open_pr_or_unsaved_work() {
  _gc_solo_fixture
  for GC_PR in NONE OPEN; do cmd_gc >/dev/null 2>&1; done
  assert_eq "$(cat "$GC_SINK")" ""
  printf 'x' > "$GC_SOLO/unsaved.txt"
  GC_PR=MERGED cmd_gc >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}
# `cel solo land` deletes a merged branch; a fresh worktree reusing its name
# must not inherit the old PR's MERGED.
test_gc_keeps_a_solo_worktree_whose_merged_pr_was_another_head() {
  _gc_solo_fixture
  GC_PR=MERGED GC_PR_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb cmd_gc >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}
test_gc_keeps_a_solo_worktree_with_a_live_process_in_it() {
  _gc_solo_fixture
  ( cd "$GC_SOLO" && exec sleep 30 ) & local p=$!
  GC_PR=MERGED cmd_gc >/dev/null 2>&1
  kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}
# The process table read once per sweep is the fast path, never the last word:
# a process that starts in the worktree after it was read (here: while the PR
# is being looked up) is seen by the live check right before the removal.
test_gc_live_recheck_sees_a_process_the_snapshot_missed() {
  _gc_solo_fixture
  export GC_LATE="$T/late.pid"
  local out p
  out="$(GC_PR=MERGED cmd_gc 2>&1)"
  p="$(cat "$GC_LATE" 2>/dev/null)" || { echo "the PR lookup never ran: $out"; rm -rf "$T"; return 1; }
  kill "$p" 2>/dev/null || true
  assert_eq "$(cat "$GC_SINK")" "" || { echo "removed under a process the snapshot missed: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "1 live" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A zombie keeps its /proc entry until reaped, but its cwd is gone for good:
# one defunct herdr-core left unreaped since the day before kept all 306
# worktrees "live". It runs nothing, so it vetoes nothing.
test_gc_a_real_zombie_does_not_veto() {
  _gc_solo_fixture
  # The exec'd sleep never waits for its exited child: a real zombie.
  bash -c 'sleep 0 & exec sleep 30' & local p=$! z="" i
  for ((i=0; i<50; i++)); do
    z="$(command pgrep -P "$p" 2>/dev/null)" && [ -n "$z" ] && [ "$(_gc_state_of "$z")" = Z ] && break
    z=""; sleep 0.1
  done
  [ -n "$z" ] || { kill "$p"; echo "no zombie made"; rm -rf "$T"; return 1; }
  local out; out="$(GC_PR=MERGED cmd_gc 2>&1)"
  kill "$p"; wait "$p" 2>/dev/null || true
  assert_eq "$(cat "$GC_SINK")" "git remove" || { echo "real zombie $z vetoed: $out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_gc_keeps_a_closed_solo_worktree_with_unmerged_commits() {
  _gc_solo_fixture
  git -C "$GC_SOLO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "never merged"
  GC_PR=CLOSED cmd_gc >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}

# GC NEVER READS THE RETIRED DELEGATION LEDGER. Beside a merged solo worktree,
# .cel/delegations.json is a DIRECTORY holding a sentinel rows file - any
# open or jq read of it errors, while a `[ -f ]` guard would see nothing -
# and delegations.lock is a directory too. The sweep runs, removes the solo
# worktree, and never mentions them. Then, proof that the name is not even
# looked up: every file syscall of a second sweep under strace, or, without
# strace, a regular ledger file whose access time must stay at the epoch.
test_gc_never_reads_the_delegation_ledger() {
  _gc_solo_fixture
  local ledger="$GC_WS/.cel/delegations.json" rows='[{"id":"X-1","state":"running","worktree":"/nowhere"}]'
  mkdir -p "$ledger" "$GC_WS/.cel/delegations.lock"
  printf '%s\n' "$rows" > "$ledger/rows.json"
  local out="$T/gc.out" rc=0
  GC_PR=MERGED cmd_gc >"$out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$out"; return 1; }
  assert_eq "$(cat "$GC_SINK")" "git remove" || { cat "$out"; return 1; }
  if grep -qiE 'delegation|ledger|skipped|directory|denied' "$out"; then
    echo "gc touched the ledger:"; cat "$out"; return 1
  fi
  : > "$GC_SINK"; rc=0
  if command -v strace >/dev/null 2>&1; then
    # strace follows every process the sweep starts: cel, its bridge shell,
    # git and the stubs.
    GC_PR=MERGED strace -f -qq -e trace=%file -o "$T/trace" "$CEL_ROOT/bin/cel" gc \
      >"$out" 2>&1 || rc=$?
    assert_eq "$rc" 0 || { cat "$out"; return 1; }
    assert_eq "$(cat "$GC_SINK")" "git remove" || { cat "$out"; return 1; }
    assert_contains "$(cat "$T/trace")" "$GC_SOLO" || return 1   # the trace saw the sweep
    if grep -q 'delegations' "$T/trace"; then
      echo "gc named the ledger:"; grep 'delegations' "$T/trace"; return 1
    fi
  else
    rm -rf "$ledger"; printf '%s\n' "$rows" > "$ledger"; touch -a -d @0 "$ledger"
    GC_PR=MERGED cmd_gc >"$out" 2>&1 || rc=$?
    assert_eq "$rc" 0 || { cat "$out"; return 1; }
    assert_eq "$(cat "$GC_SINK")" "git remove" || { cat "$out"; return 1; }
    assert_eq "$(stat -c %X "$ledger")" 0 || { echo "gc read the ledger file"; return 1; }
  fi
  rm -rf "$T"
}

test_gc_vetoes_unknown_discovery_instead_of_discovering_orphans() {
  _gc_managed_fixture
  for GC_DISCOVERY_FAIL in workspace pane agent; do cmd_gc >/dev/null; done
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}

test_gc_merged_and_closed_prs_do_not_erase_dirty_or_new_commits() {
  _gc_managed_fixture
  printf 'new work\n' > "$GC_WT/work.txt"
  for GC_PR in MERGED CLOSED; do cmd_gc >/dev/null; done
  git -C "$GC_WT" add work.txt
  git -C "$GC_WT" -c user.email=t@t -c user.name=t commit -qm work
  for GC_PR in MERGED CLOSED; do cmd_gc >/dev/null; done
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}

_gc_idle_fixture() {
  _gc_managed_fixture
  # Control only the uptime read. A fresh CI host may not yet have two
  # hours of uptime to backdate into; process ownership stays real /proc.
  GC_UPTIME=10000
  read() {
    if [[ "$(readlink /proc/self/fd/0)" == /proc/uptime ]]; then
      builtin read "$@" <<< "$GC_UPTIME 0"
    else
      builtin read "$@"
    fi
  }
  CEL_MANIFEST="$T/agents.yaml"
  printf 'agents:\n  bash:\n    role_injection: {strategy: append_flag_file, flag: --role-file}\n' > "$CEL_MANIFEST"
  printf 'reviewer role\n' > "$GC_WS/.cel/role-reviewer.md"
  # The test owns this process. It blocks on a FIFO without a busy loop or
  # descendants; production identity reads its real /proc argv/env/stat.
  mkfifo "$T/input"
  exec {GC_INPUT}<>"$T/input"
  printf 'read -r line\n' > "$T/agent.sh"
  HERDR_PANE_ID=w1:p1 bash "$T/agent.sh" --role-file "$GC_WS/.cel/role-reviewer.md" < "$T/input" &
  GC_PID=$!
  # -9, and no bare `wait`: a fixture that ignores TERM (the pi case this
  # ticket is about) would otherwise hang the whole suite - it hung it for
  # three hours once.
  trap 'builtin kill -9 "$GC_PID" 2>/dev/null || true; rm -rf "$T"' EXIT
  GC_AGENTS="$(jq -n --arg d "$PWD" '{result:{agents:[{pane_id:"w1:p1",name:"widget-task",agent:"bash",cwd:$d,agent_status:"idle",terminal_id:"term-1",state_change_seq:4,agent_session:{value:"session-1"}}]}}')"
  pgrep() { printf '%s\n' "$GC_PID"; }
  kill() { printf '%s\n' "$*" >> "$GC_SINK"; }
  reaped=0
}

_gc_age_observation() {
  GC_UPTIME=$((GC_UPTIME + 7200))
}

test_gc_reaps_only_after_observed_idle_duration_for_exact_owned_process() {
  _gc_idle_fixture
  # Wait for the child to exec bash without using elapsed time as evidence.
  local i identity=""
  for ((i=0;i<100;i++)); do
    identity="$(_gc_process_identity "$GC_PID" "$GC_AGENTS" demo)" && break
    sleep 0.01
  done
  [ -n "$identity" ] || { echo "test process did not start"; return 1; }
  _gc_reap 1 0 "$GC_AGENTS" demo
  assert_eq "$(cat "$GC_SINK")" ""
  _gc_age_observation
  _gc_reap 1 0 "$GC_AGENTS" demo
  assert_eq "$(cat "$GC_SINK")" "-TERM $GC_PID"
}

test_gc_old_working_process_never_loses_its_veto() {
  _gc_idle_fixture
  local i
  for ((i=0;i<100;i++)); do _gc_process_identity "$GC_PID" "$GC_AGENTS" demo >/dev/null && break; sleep 0.01; done
  _gc_reap 1 0 "$GC_AGENTS" demo
  _gc_age_observation
  GC_AGENTS="$(printf '%s' "$GC_AGENTS" | jq '.result.agents[0].agent_status = "working"')"
  _gc_reap 1 0 "$GC_AGENTS" demo
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(jq '.idle | length' "${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-idle.json")" 0
}

test_gc_resume_sequence_and_unknown_identity_reset_idle_observation() {
  _gc_idle_fixture
  local i
  for ((i=0;i<100;i++)); do _gc_process_identity "$GC_PID" "$GC_AGENTS" demo >/dev/null && break; sleep 0.01; done
  _gc_reap 1 0 "$GC_AGENTS" demo
  _gc_age_observation
  GC_AGENTS="$(printf '%s' "$GC_AGENTS" | jq '.result.agents[0].state_change_seq += 2')"
  _gc_reap 1 0 "$GC_AGENTS" demo
  assert_eq "$(cat "$GC_SINK")" ""
  GC_AGENTS="$(printf '%s' "$GC_AGENTS" | jq '.result.agents[0].pane_id = "different-pane"')"
  _gc_reap 1 0 "$GC_AGENTS" demo
  assert_eq "$(jq '.idle | length' "${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-idle.json")" 0
}

# A real hand-started process in a /tmp directory, the only one the reap pass
# is shown (a pgrep on PATH), under a working agent's pane: it is never
# signalled - it is still running after the sweep.
test_gc_never_reaps_day_old_working_or_hand_started_tmp_processes() {
  _gc_managed_fixture
  GC_PR=OPEN
  local dir; dir="$(mktemp -d -p /tmp manual-agent.XXXXXX)"
  ( cd "$dir" && exec sleep 60 ) & export GC_REAP_PID=$!
  GC_AGENTS="$(jq -n --arg d "$dir" '{result:{agents:[{pane_id:"w9:p1",cwd:$d,agent_status:"working"}]}}')"
  printf '#!/bin/sh\nprintf "%%s\\n" "$GC_REAP_PID"\n' > "$T/stub/pgrep"; chmod +x "$T/stub/pgrep"
  local out alive=0
  out="$(cmd_gc --reap 1 2>&1)"
  kill -0 "$GC_REAP_PID" 2>/dev/null && alive=1
  kill "$GC_REAP_PID" 2>/dev/null || true; wait "$GC_REAP_PID" 2>/dev/null || true; rm -rf "$dir"
  assert_eq "$(cat "$GC_SINK")" "" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$alive" 1 || { echo "gc --reap signalled a hand-started process: $out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_gc_unknown_ownership_does_not_reuse_an_old_idle_clock() {
  _gc_idle_fixture
  local i
  for ((i=0;i<100;i++)); do _gc_process_identity "$GC_PID" "$GC_AGENTS" demo >/dev/null && break; sleep 0.01; done
  _gc_reap 1 0 "$GC_AGENTS" demo
  _gc_age_observation
  rm "$GC_WS/.cel/role-reviewer.md"
  _gc_reap 1 0 "$GC_AGENTS" demo
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(jq '.idle | length' "${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-idle.json")" 0
}

test_gc_squash_merge_accepts_only_the_exact_clean_merged_head() {
  _gc_managed_fixture
  git -C "$GC_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m feature
  local merged_head; merged_head="$(git -C "$GC_WT" rev-parse HEAD)"
  export GC_MERGED_HEAD="$merged_head"
  cmd_gc >/dev/null
  assert_eq "$(cat "$GC_SINK")" "herdr remove"
  : > "$GC_SINK"
  git -C "$GC_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m later
  cmd_gc >/dev/null
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}

test_gc_names_preserved_unlanded_work() {
  _gc_managed_fixture
  GC_PR=NONE
  GIT_AUTHOR_DATE='2000-01-01T00:00:00+0000' GIT_COMMITTER_DATE='2000-01-01T00:00:00+0000' \
    git -C "$GC_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m unlanded
  local out; out="$(cmd_gc)"
  assert_eq "$(cat "$GC_SINK")" ""
  assert_contains "$out" "$GC_WT"
  rm -rf "$T"
}

# --- the launch environment, not argv -------------------------------------
# pi rewrites its own argv (process.title): /proc/<pid>/cmdline of a live pi
# worker is `pi` and padding, so the role path the old identity gate looked
# for is never there and every pi worker on the box read as unidentified -
# 0 reaped, 0 removed, for weeks. The launcher's own variables survive that
# rewrite because /proc/<pid>/environ is fixed at exec.
_gc_env_fixture() {
  _gc_managed_fixture
  GC_UPTIME=10000
  read() {
    if [[ "$(readlink /proc/self/fd/0)" == /proc/uptime ]]; then
      builtin read "$@" <<< "$GC_UPTIME 0"
    else
      builtin read "$@"
    fi
  }
  CEL_MANIFEST="$T/agents.yaml"
  { printf 'agents:\n'
    printf '  bash:\n    role_injection: {strategy: append_flag_file, flag: --role-file}\n'
    printf '  pi:\n    role_injection: {strategy: append_flag_file, flag: --append-system-prompt}\n    signal: int\n'
  } > "$CEL_MANIFEST"
  printf 'reviewer role\n' > "$GC_WS/.cel/role-reviewer.md"
  # A real process whose comm is `pi` and whose argv holds no role path: a
  # copy of bash under that name reproduces the rewrite without pi installed.
  mkdir -p "$T/bin"
  cp "$(command -v bash)" "$T/bin/pi"
  mkfifo "$T/input"
  exec {GC_INPUT}<>"$T/input"
  printf 'read -r line\n' > "$T/agent.sh"
  GC_AGENTS="$(jq -n --arg d "$PWD" '{result:{agents:[{pane_id:"w1:p1",name:"widget-task",agent:"pi",cwd:$d,agent_status:"idle",terminal_id:"term-1",state_change_seq:4,agent_session:{value:"session-1"}}]}}')"
  pgrep() { printf '%s\n' "$GC_PID"; }
  reaped=0
}

_gc_spawn_pi() { # <marked 0|1>
  # --default-signal=INT: the runner starts each test asynchronously, so this
  # shell has SIGINT IGNORED and every child would inherit that. The fixture
  # would then survive the INT the reap depends on for a reason that has
  # nothing to do with the code under test.
  if [ "$1" -eq 1 ]; then
    env --default-signal=INT HERDR_PANE_ID=w1:p1 CEL_ROLE=reviewer \
        CEL_ROLE_FILE="$GC_WS/.cel/role-reviewer.md" CEL_WORKSPACE="$GC_WS" \
        "$T/bin/pi" "$T/agent.sh" < "$T/input" &
  else
    env --default-signal=INT HERDR_PANE_ID=w1:p1 "$T/bin/pi" "$T/agent.sh" < "$T/input" &
  fi
  GC_PID=$!
  trap 'builtin kill -9 "$GC_PID" 2>/dev/null || true; rm -rf "$T"' EXIT
  local i
  for ((i=0;i<200;i++)); do
    [ "$(cat "/proc/$GC_PID/comm" 2>/dev/null)" = pi ] && return 0
    sleep 0.01
  done
  echo "test process did not start"; return 1
}

test_gc_identity_accepts_the_launch_environment_when_argv_is_rewritten() {
  _gc_env_fixture
  _gc_spawn_pi 1 || return 1
  local identity; identity="$(_gc_process_identity "$GC_PID" "$GC_AGENTS" demo)" \
    || { echo "an environment-marked pi reviewer was not identified"; return 1; }
  assert_contains "$identity" "$GC_WS/.cel/role-reviewer.md"
}

test_gc_identity_rejects_a_runtime_carrying_neither_marker() {
  _gc_env_fixture
  _gc_spawn_pi 0 || return 1
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo
}

# The environment is evidence only when it MATCHES: a role file outside the
# registered workspace, a root/orchestrator role, or a workspace the registry
# does not know proves nothing, and the argv fallback finds nothing either.
_gc_spawn_pi_env() { # <role-file> <workspace>
  env --default-signal=INT HERDR_PANE_ID=w1:p1 CEL_ROLE=reviewer \
      CEL_ROLE_FILE="$1" CEL_WORKSPACE="$2" \
      "$T/bin/pi" "$T/agent.sh" < "$T/input" &
  GC_PID=$!
  trap 'builtin kill -9 "$GC_PID" 2>/dev/null || true; rm -rf "$T"' EXIT
  local i
  for ((i=0;i<200;i++)); do
    [ "$(cat "/proc/$GC_PID/comm" 2>/dev/null)" = pi ] && return 0
    sleep 0.01
  done
  echo "test process did not start"; return 1
}

test_gc_identity_rejects_a_mismatched_launch_environment() {
  _gc_env_fixture
  mkdir -p "$T/elsewhere/.cel"
  printf 'reviewer role\n' > "$T/elsewhere/.cel/role-reviewer.md"
  printf 'root role\n' > "$GC_WS/.cel/role-root.md"
  _gc_spawn_pi_env "$T/elsewhere/.cel/role-reviewer.md" "$GC_WS" || return 1
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo || return 1
  builtin kill -9 "$GC_PID" 2>/dev/null || true
  _gc_spawn_pi_env "$GC_WS/.cel/role-reviewer.md" "$T/elsewhere" || return 1
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo || return 1
  builtin kill -9 "$GC_PID" 2>/dev/null || true
  _gc_spawn_pi_env "$GC_WS/.cel/role-root.md" "$GC_WS" || return 1
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo
}

# Older omp and claude panes were launched before the variables existed and
# must keep working until they restart, so the argv scan stays as a fallback.
test_gc_identity_still_accepts_the_legacy_argv_stamp() {
  _gc_idle_fixture
  local i identity=""
  for ((i=0;i<200;i++)); do
    identity="$(_gc_process_identity "$GC_PID" "$GC_AGENTS" demo)" && break
    sleep 0.01
  done
  assert_contains "$identity" "$GC_WS/.cel/role-reviewer.md"
}

# A live agent whose herdr session id is null (observed on two omp panes)
# could never pass the gate. The environment proof stands in for it; nothing
# stands in for it when there is no proof.
test_gc_null_agent_session_passes_only_with_the_launch_environment() {
  _gc_env_fixture
  GC_AGENTS="$(printf '%s' "$GC_AGENTS" | jq '.result.agents[0].agent_session.value = null')"
  _gc_spawn_pi 1 || return 1
  _gc_process_identity "$GC_PID" "$GC_AGENTS" demo >/dev/null \
    || { echo "a null session refused an environment-marked worker"; return 1; }
  builtin kill -9 "$GC_PID" 2>/dev/null || true
  _gc_spawn_pi 0 || return 1
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo
}

# pi ignores SIGTERM, so an identified idle pi would have been "reaped" and
# still be running. INT first, then TERM after the grace, and never -9: a
# worker holding a half-written commit is worth more than a tidy process list.
test_gc_reaps_a_pi_that_ignores_term_but_exits_on_int() {
  _gc_env_fixture
  CEL_GC_GRACE=1
  printf 'trap "" TERM\nread -r line\n' > "$T/agent.sh"
  _gc_spawn_pi 1 || return 1
  local i
  for ((i=0;i<200;i++)); do _gc_process_identity "$GC_PID" "$GC_AGENTS" demo >/dev/null && break; sleep 0.01; done
  _gc_reap 1 0 "$GC_AGENTS" demo
  _gc_age_observation
  # NOT in a command substitution: _gc_reap's counters are what is asserted,
  # and a subshell would throw them away.
  _gc_reap 1 0 "$GC_AGENTS" demo > "$T/reap.out"
  assert_contains "$(cat "$T/reap.out")" "reaped idle plane pid $GC_PID"
  assert_eq "$reaped" 1
}

test_gc_reports_a_stubborn_worker_rather_than_killing_it() {
  _gc_env_fixture
  CEL_GC_GRACE=1
  printf 'trap "" TERM INT\nwhile :; do read -r line; done\n' > "$T/agent.sh"
  _gc_spawn_pi 1 || return 1
  local i
  for ((i=0;i<200;i++)); do _gc_process_identity "$GC_PID" "$GC_AGENTS" demo >/dev/null && break; sleep 0.01; done
  _gc_reap 1 0 "$GC_AGENTS" demo
  _gc_age_observation
  _gc_reap 1 0 "$GC_AGENTS" demo > "$T/reap.out" 2>&1
  assert_contains "$(cat "$T/reap.out")" "did not exit"
  assert_eq "$reaped" 0
  assert_eq "${GC_KEPT[stubborn]:-0}" 1
  [ -d "/proc/$GC_PID" ] || { echo "GC killed a worker it could not stop politely"; return 1; }
}

# One number for every kept row made a completely blind GC print the same
# line as an idle one, which is why the argv breakage ran for weeks.
test_gc_kept_line_renders_reasons_in_order_and_omits_zeros() {
  _gc_keep_reset
  GC_KEPT=([live]=12 [unlanded]=9 [unidentified]=12)
  assert_eq "$(_gc_kept_line summary)" " (12 live, 9 unlanded, 12 unidentified)"
  _gc_keep_reset
  assert_eq "$(_gc_kept_line summary)" ""
  _gc_keep_reset
  GC_KEPT=([unidentified]=3)
  assert_eq "$(_gc_kept_line doctor)" "gc: 3 worktrees unidentified - cel gc --dry-run to see them"
  _gc_keep_reset
  assert_eq "$(_gc_kept_line doctor)" ""
}

test_gc_names_the_directories_it_could_not_identify() {
  _gc_managed_fixture
  GC_AGENTS="$(jq -n --arg d "$GC_WT" '{result:{agents:[{pane_id:"w1:p1",cwd:$d,agent_status:"idle"}]}}')"
  GC_PID=0
  local out; out="$(cmd_gc)"
  assert_eq "$(cat "$GC_SINK")" ""
  assert_contains "$out" "1 unidentified"
  assert_contains "$out" "$GC_WT"
  rm -rf "$T"
}

# ------------------------------------------------------------- cel gc --box
# The box is a resource the factory spends. `cel gc` is unchanged by default;
# --box runs the box sweepers AFTER the worktree pass, because a freed
# worktree may be the last reference to a cache entry.

_gc_box_fixture() {
  _gc_managed_fixture
  export CEL_BOX_RM_LOG="$T/box-removed"
  : > "$CEL_BOX_RM_LOG"
  mkdir -p "$HOME/.bun/install/cache" "${XDG_CACHE_HOME:-$HOME/.cache}/cel" "$HOME/restore"
  printf 'aged\n' > "$HOME/.bun/install/cache/old-package"
  touch -d '60 days ago' "$HOME/.bun/install/cache/old-package"
  printf 'irreplaceable\n' > "$HOME/restore/profile-dump.tar"
  touch -d '400 days ago' "$HOME/restore/profile-dump.tar"
  # NEVER the real docker: this fixture drives the box sweepers, and a
  # resolvable docker here would prune the box the suite is running on.
  export CEL_BOX_DOCKER=cel-no-such-docker
}

test_gc_without_box_sweeps_no_box_litter_at_all() {
  _gc_box_fixture
  local out; out="$(cmd_gc)"
  assert_eq "$(cat "$GC_SINK")" "herdr remove"
  assert_eq "$(cat "$CEL_BOX_RM_LOG")" ""
  case "$out" in *box:*) printf 'plain cel gc mentioned the box sweep\n' >&2; return 1;; esac
  rm -rf "$T"
}

test_gc_box_sweeps_after_the_worktree_pass_and_counts_every_class() {
  _gc_box_fixture
  local out; out="$(cmd_gc --box)"
  assert_eq "$(cat "$GC_SINK")" "herdr remove"
  assert_contains "$out" "worktrees removed"
  assert_contains "$out" "box:"
  assert_contains "$out" caches
  assert_contains "$out" ours
  assert_contains "$(cat "$CEL_BOX_RM_LOG")" "$HOME/.bun/install/cache/old-package"
  rm -rf "$T"
}

# Docker absent is a normal box: the class is reported as skipped, never as
# zero bytes freed, and never as a failure.
test_gc_box_reports_docker_skipped_when_docker_is_not_on_path() {
  _gc_box_fixture
  local out; out="$(cmd_gc --box)"
  assert_contains "$out" "docker"
  assert_contains "$out" "skipped"
  rm -rf "$T"
}

# --dry-run covers the new work exactly as it covers the old.
test_gc_box_dry_run_reports_bytes_and_removes_nothing() {
  _gc_box_fixture
  local out; out="$(cmd_gc --box --dry-run)"
  assert_contains "$out" "box:"
  assert_eq "$(cat "$CEL_BOX_RM_LOG")" ""
  assert_eq "$(cat "$GC_SINK")" ""
  [ -e "$HOME/.bun/install/cache/old-package" ] || { printf 'dry run removed a cache entry\n' >&2; return 1; }
  rm -rf "$T"
}

# Class-three paths are NEVER swept by any flag, including --box with --reap.
test_gc_box_never_touches_a_class_three_path_even_with_reap() {
  _gc_box_fixture
  cmd_gc --box --reap 12 >/dev/null 2>&1 || true
  case "$(cat "$CEL_BOX_RM_LOG")" in
    *"$HOME/restore"*) printf 'gc --box --reap took a class-three path\n' >&2; return 1;;
  esac
  [ -e "$HOME/restore/profile-dump.tar" ] || { printf 'the dump is gone\n' >&2; return 1; }
  rm -rf "$T"
}

test_gc_rejects_unknown_arguments_and_names_box() {
  _gc_managed_fixture
  assert_fails cmd_gc --sweep-everything || { rm -rf "$T"; return 1; }
  local out; out="$(cmd_gc --nope 2>&1 || true)"
  assert_contains "$out" "--box" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ------------------------------------------------------- the reviewer pass
# A reviewer exists to review one pull request, and when that pull request
# closes the reviewer is done. Not idle-for-a-while, not probably-finished -
# done, by a fact about the world. Cleanup never looked at them because a
# reviewer runs in the orchestrator's own checkout, not under ~/.herdr/worktrees.
#
# Driven through `cel gc` as a user runs it: herdr and gh are executables
# first on PATH ($T/stub); the bash rules the pass asks through its bridge
# are overridden in $T/stubs.sh (CEL_BRIDGE_TEST_STUBS, the suite's bridge
# seam). The roster gc reads is $T/roster.gc on its first ask, and what
# `herdr agent list` says ($T/agents.json) on every later one - a release
# asks again whether anything stands in the checkout it would drop.
_gc_reviewer_fixture() {
  T="$(mktemp -d)"
  export HOME="$T/home" CEL_REVIEWERS_STATE="$T/reviewers.json" CEL_REGISTRY="$T/registry.yaml" \
    XDG_STATE_HOME="$T/state" XDG_DATA_HOME="$T/data" CEL_BRIDGE_TEST_STUBS="$T/stubs.sh" GC_T="$T"
  rt_fixture_install
  mkdir -p "$HOME" "$T/ws/repos/widget" "$T/stub"
  # gc asks only about a repo its workspace declares: widget on GitHub.
  printf 'name: rvws\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$T/ws/workspace.yaml"
  registry_add rvws "$T/ws" ""
  export GC_SINK="$T/sink" GC_PR_STATE=MERGED GC_PR_HEAD="" GC_GH=""
  : > "$GC_SINK"
  GC_REVIEW_STATUS=idle
  reviewers_record "$T/ws" widget 71 w1:p3 widget-pr-71-review
  cat > "$CEL_BRIDGE_TEST_STUBS" <<'SH'
cel_agent_list() {
  local r
  if [ -f "$GC_T/roster.gc" ]; then r="$(cat "$GC_T/roster.gc")"; rm -f "$GC_T/roster.gc"
  else r="$(herdr agent list)" || return 1; fi
  jq -e '.result.agents | type == "array"' >/dev/null 2>&1 <<<"$r" || return 1
  printf '%s\n' "$r"
}
boxguard_pressure() { return 1; }
SH
  cat > "$T/stub/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[]}}';;
  "pane list") printf '{"result":{"panes":[]}}';;
  "agent list") cat "$GC_T/agents.json";;
  "pane close") printf 'close %s\n' "$3" >> "$GC_SINK";;
  "pane process-info") exit 1;;  # a pane's process is not proven: no workspace attributed
  *) printf 'herdr %s\n' "$*" >> "$GC_SINK"; exit 1;;
esac
SH
  # GC_GH, when set, logs every ask; a repo named from a deleted folder or a
  # checkout name is no repo gh knows.
  cat > "$T/stub/gh" <<'SH'
#!/usr/bin/env bash
[ -z "$GC_GH" ] || printf '%s\n' "$*" >> "$GC_GH"
case "$*" in *"(deleted)"*|*"widget-pr-"*) exit 1;; esac
[ "$1 $2" = "pr view" ] && [ "$GC_PR_STATE" != UNKNOWN ] || exit 1
jq -n --arg s "$GC_PR_STATE" --arg h "$GC_PR_HEAD" '{state:$s} + (if $h == "" then {} else {headRefOid:$h} end)'
SH
  chmod +x "$T/stub/herdr" "$T/stub/gh"
  export PATH="$T/stub:$PATH"
}

_gc_reviewer_agents() { # the herdr roster this reviewer's pane appears in
  jq -n --arg s "$GC_REVIEW_STATUS" \
    '{result:{agents:[{pane_id:"w1:p3",name:"widget-pr-71-review",cwd:"/w/repos/widget",agent_status:$s}]}}'
}

_gc_rv_stub() { printf '%s\n' "$1" >> "$CEL_BRIDGE_TEST_STUBS"; } # <bash>: a bridge override

# One `cel gc`: <dry 0|1> [the roster gc reads] [the roster after that read,
# else GC_LATER_ROSTER, else the same]
_gc_rv_gc() {
  local roster="${2:-$(_gc_reviewer_agents)}"
  printf '%s' "$roster" > "$T/roster.gc"
  printf '%s' "${3:-${GC_LATER_ROSTER:-$roster}}" > "$T/agents.json"
  if [ "$1" = 1 ]; then cmd_gc --dry-run; else cmd_gc; fi
}

_gc_rv_closed() { # <gc output> -> its summary's count of reviewers closed
  printf '%s\n' "$1" | sed -n 's/^gc: [0-9]* worktrees removed, \([0-9]*\) reviewers closed.*/\1/p'
}

test_gc_keeps_rex_reviewers_without_herdr_controls_or_checkout_release() {
  _gc_reviewer_fixture
  local agents pane='rex/session:fixture/block:fixture' out
  reviewers_write "$(reviewers_rows | jq --arg p "$pane" 'map(.pane = $p | .backend = "rex")')"
  agents="$(_gc_reviewer_agents | jq --arg p "$pane" '.result.agents[0] |= (.pane_id = $p | .backend = "rex")')"
  _gc_rv_stub 'reviewer_checkout_release() { printf "release\n" >> "$GC_SINK"; }'
  out="$(_gc_rv_gc 0 "$agents" 2>&1)"
  assert_eq "$(cat "$GC_SINK")" ''
  assert_eq "$(reviewers_find "$T/ws" widget 71 | jq -r .pane)" "$pane"
  assert_eq "$(_gc_rv_closed "$out")" 0
  rm -rf "$T"
}

test_gc_adopts_rex_reviewers_with_backend_identity_and_does_not_close_them() {
  _gc_reviewer_fixture
  local agents pane='rex/session:fixture/block:fixture'
  reviewers_write '[]'
  agents="$(_gc_reviewer_agents | jq --arg p "$pane" '.result.agents[0] |= (.pane_id = $p | .backend = "rex")')"
  _gc_rv_gc 0 "$agents" >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" ''
  assert_eq "$(reviewers_find "$T/ws" widget 71 | jq -r .backend)" rex
  assert_eq "$(reviewers_find "$T/ws" widget 71 | jq -r .pane)" "$pane"
  rm -rf "$T"
}

test_gc_unreadable_roster_cannot_drop_reviewer_records_or_checkouts() {
  _gc_reviewer_fixture
  _gc_rv_stub 'reviewer_checkout_release() { printf "release\n" >> "$GC_SINK"; }'
  local out; out="$(_gc_rv_gc 0 '{}' 2>&1)"
  assert_contains "$out" "GC skipped"
  assert_eq "$(cat "$GC_SINK")" ''
  assert_eq "$(reviewers_rows | jq length)" 1
  rm -rf "$T"
}

# An unreadable registry refuses admission (tests/run-cmd.test.sh); the sweep
# is what recovers it. It has just read the live roster, so the reviewers it
# keeps become the new index, and the unreadable file is kept aside as
# evidence - with live reviewers to write back, and without.
test_gc_rebuilds_an_unreadable_reviewer_registry_from_the_live_roster() {
  _gc_reviewer_fixture
  GC_PR_STATE=OPEN
  printf 'not json' > "$CEL_REVIEWERS_STATE"
  _gc_rv_gc 0 >/dev/null 2>&1
  assert_eq "$(reviewers_rows | jq -c '[.[] | [.repo, (.pr | tostring), .pane]]')" '[["widget","71","w1:p3"]]' || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$CEL_REVIEWERS_STATE".corrupt-*)" 'not json' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  _gc_reviewer_fixture
  printf 'not json' > "$CEL_REVIEWERS_STATE"
  _gc_rv_gc 0 '{"result":{"agents":[]}}' >/dev/null 2>&1
  assert_eq "$(reviewers_rows)" '[]' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A dry run rebuilds nothing: the unreadable file stays exactly as it was.
test_gc_dry_run_leaves_an_unreadable_reviewer_registry_alone() {
  _gc_reviewer_fixture
  printf 'not json' > "$CEL_REVIEWERS_STATE"
  _gc_rv_gc 1 >/dev/null 2>&1
  assert_eq "$(cat "$CEL_REVIEWERS_STATE")" 'not json'
  rm -rf "$T"
}

# The targeted retirement asked from workspace B never picks a row with no
# workspace while workspace A also has the repo: that reviewer may be A's.
test_gc_targeted_retirement_ignores_a_workspace_less_row_another_workspace_may_own() {
  _gc_reviewer_fixture
  local a="$T/a" b="$T/b" out rc=0
  mkdir -p "$a/repos/widget" "$b/repos/widget"
  export CEL_REGISTRY="$T/registry.yaml"
  registry_add alpha "$a" ""; registry_add beta "$b" ""
  printf '%s\n' '[{"repo":"widget","pr":12,"pane":"rex/s/b","agent":"widget-pr-12-review","backend":"rex"}]' > "$CEL_REVIEWERS_STATE"
  cel_agent_list() { printf '%s\n' '{"result":{"agents":[]}}'; }
  rex_reviewer_retire() { printf 'retire %s\n' "$*" >> "$GC_SINK"; printf '{"status":"eligible"}\n'; }
  out="$(reviewer_retire_target "$b" widget 12 1)" || rc=$?
  assert_eq "$rc" 4 || { rm -rf "$T"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .reason)" no_reviewer_for_pull_request || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$GC_SINK")" ''
  rm -rf "$T"
}

test_gc_closes_a_reviewer_whose_pr_is_merged_or_closed() {
  local state
  for state in MERGED CLOSED; do
    _gc_reviewer_fixture
    GC_PR_STATE="$state"
    _gc_rv_gc 0 >/dev/null
    assert_eq "$(cat "$GC_SINK")" "close w1:p3"
    assert_eq "$(reviewers_rows | jq -r length)" 0
    rm -rf "$T"
  done
}

# A reviewer waiting a day for a worker to push is doing its job.
test_gc_leaves_an_open_prs_reviewer_alone_however_old_the_row() {
  _gc_reviewer_fixture
  GC_PR_STATE=OPEN
  reviewers_write "$(reviewers_rows | jq -c '[.[] | .started_at = 1]')"
  _gc_rv_gc 0 >/dev/null
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_rows | jq -r length)" 1
  rm -rf "$T"
}

# This file's whole history is bugs where "could not tell" was read as
# "nothing there".
test_gc_keeps_a_reviewer_whose_pr_state_cannot_be_read_and_names_it() {
  _gc_reviewer_fixture
  GC_PR_STATE=UNKNOWN
  local out; out="$(_gc_rv_gc 0 2>&1)"
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_rows | jq -r length)" 1
  assert_contains "$out" "UNKNOWN: cannot read the state of widget#71"
  rm -rf "$T"
}

# A reviewer mid-sentence on a PR that merged a second ago keeps its pane.
test_gc_never_closes_a_working_reviewer_even_on_a_merged_pr() {
  _gc_reviewer_fixture
  GC_REVIEW_STATUS=working
  local out; out="$(_gc_rv_gc 0 2>&1)"
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_rows | jq -r length)" 1
  assert_contains "$out" "reviewer for widget#71 is working on a MERGED PR - kept until it is idle"
  rm -rf "$T"
}

test_gc_reviewer_dry_run_closes_nothing_and_says_what_it_would_close() {
  _gc_reviewer_fixture
  local out; out="$(_gc_rv_gc 1)"
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_rows | jq -r length)" 1
  assert_contains "$out" "would close the reviewer for widget#71 (PR MERGED, pane w1:p3)"
  rm -rf "$T"
}

# A pane that has gone by other means leaves a row behind; a stale row must
# not make `cel gc` fail, and must not survive the sweep either.
test_gc_drops_a_reviewer_row_whose_pane_is_already_gone() {
  _gc_reviewer_fixture
  _gc_rv_gc 0 '{"result":{"agents":[]}}' >/dev/null
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_rows | jq -r length)" 0
  rm -rf "$T"
}

# The summary counts reviewers and their checkouts beside worktrees, and says
# so when there were none: a sweep that reports nothing is indistinguishable
# from one that never looked.
test_gc_summary_counts_reviewers_closed_even_when_there_were_none() {
  _gc_managed_fixture
  export CEL_REVIEWERS_STATE="$T/reviewers.json"
  local out; out="$(cmd_gc)"
  assert_contains "$out" "0 reviewers closed"
  assert_contains "$out" "0 review checkouts removed"
  rm -rf "$T"
}

# THE REGISTRY IS AN INDEX, NOT THE DEFINITION OF EXISTENCE. The first cut of
# this pass read only the rows `cel run reviewer` writes, so on the box that
# produced this ticket it reported "0 reviewers closed" with seven idle
# reviewer panes sitting in front of it: every one of them predated the
# registry. A reviewer pane is recognisable by the name cel run gives it
# (<repo>-pr-<n>-review), and an unrecorded one gets exactly the same rules.
test_gc_closes_an_unrecorded_reviewer_pane_found_by_its_name() {
  _gc_reviewer_fixture
  reviewers_write '[]'
  _gc_rv_gc 0 >/dev/null
  assert_eq "$(cat "$GC_SINK")" "close w1:p3"
  assert_eq "$(reviewers_rows | jq -r length)" 0
  rm -rf "$T"
}

# An unrecorded reviewer that is still needed is ADOPTED rather than left
# unknown: the index catches up, so the next `cel run reviewer` for that PR
# reuses the pane instead of splitting another.
test_gc_adopts_an_unrecorded_reviewer_whose_pr_is_still_open() {
  _gc_reviewer_fixture
  reviewers_write '[]'
  GC_PR_STATE=OPEN
  _gc_rv_gc 0 >/dev/null
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_find "$T/ws" widget 71 | jq -r .pane)" w1:p3
  rm -rf "$T"
}

# The vetoes are not weaker for a pane nobody recorded.
test_gc_never_closes_a_working_or_unreadable_unrecorded_reviewer() {
  _gc_reviewer_fixture
  reviewers_write '[]'
  GC_REVIEW_STATUS=working
  _gc_rv_gc 0 >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" ""
  GC_REVIEW_STATUS=idle GC_PR_STATE=UNKNOWN
  reviewers_write '[]'
  local out; out="$(_gc_rv_gc 0 2>&1)"
  assert_eq "$(cat "$GC_SINK")" ""
  assert_contains "$out" "widget#71"
  rm -rf "$T"
}

# A recorded reviewer and the same pane on the roster are ONE reviewer: the
# pane must not be closed twice or counted twice.
test_gc_counts_a_recorded_and_discovered_pane_once() {
  _gc_reviewer_fixture
  local out; out="$(_gc_rv_gc 0)"
  assert_eq "$(cat "$GC_SINK")" "close w1:p3"
  assert_eq "$(_gc_rv_closed "$out")" 1
  rm -rf "$T"
}

# LAST WRITE WINS IS A LOST ROW. The sweep reads the registry once, then
# spends seconds in `gh` per reviewer; a `cel run reviewer` that records a
# brand-new row in that window was silently erased by the sweep's final
# write, and the next call for that PR split a duplicate pane - defeating
# the one-reviewer-per-PR guarantee this very pass exists to give. The write
# back merges under a lock instead of overwriting from a stale snapshot.
test_gc_does_not_erase_a_reviewer_recorded_while_it_was_sweeping() {
  _gc_reviewer_fixture
  # `cel run reviewer --pr 99` lands while this sweep asks the forge.
  _gc_rv_stub 'ws_gh() {
  [ "$2 $3" != "pr view" ] || reviewers_record "$GC_T/ws" gadget 99 w1:p9 gadget-pr-99-review >/dev/null
  shift; gh "$@"
}'
  _gc_rv_gc 0 >/dev/null
  assert_eq "$(cat "$GC_SINK")" "close w1:p3"
  assert_eq "$(reviewers_find "$T/ws" gadget 99 | jq -r .pane)" w1:p9
  assert_fails reviewers_find "$T/ws" widget 71
  rm -rf "$T"
}

# A Rex agent in a checkout is a veto until Rex has a backend-specific
# retirement proof: herdr is never asked about its pane.
test_gc_rex_presence_vetoes_checkout_removal_without_herdr_process_info() {
  T="$(mktemp -d)"
  GC_WT="$T/wt"; mkdir -p "$GC_WT"
  GC_SINK="$T/sink"; : > "$GC_SINK"
  GC_AGENTS="$(jq -nc --arg w "$GC_WT" \
    '{result:{agents:[{pane_id:"rex/session:fixture/block:fixture",backend:"rex",name:"widget-task",cwd:$w,agent_status:"idle"}]}}')"
  herdr() { printf '%s\n' "$*" >> "$GC_SINK"; return 1; }
  assert_fails _gc_agents_removable "$GC_AGENTS" "$GC_WT" demo
  assert_eq "$(cat "$GC_SINK")" ''
  # A descendant cwd protects the parent checkout too.
  GC_AGENTS="$(printf '%s' "$GC_AGENTS" | jq '.result.agents[0].cwd += "/src"')"
  assert_fails _gc_agents_removable "$GC_AGENTS" "$GC_WT" demo
  assert_eq "$(cat "$GC_SINK")" ''
  rm -rf "$T"
}

# THE EMPTY PANES. An agent that quit leaves its shell behind. Only a bare
# shell in a clean checkout (or a deleted one) is empty - a service,
# an editor, an owner's shell and a layout's pane are all kept. Driven
# through `cel gc`: herdr names the panes (GC_PANES_FILE) and each pane's
# foreground ($GC_FG/<pane>: a process name; none: a bare zsh whose pid is
# GC_SHELL, a real process of this test with no child). The fixture's
# worktree itself is kept by its unreadable PR; closes go to GC_CLOSED.
_gc_empty_fixture() {
  _gc_managed_fixture
  export GC_PR=UNKNOWN GC_PANES_FILE="$T/panes.json" GC_FG="$T/fg" GC_CLOSED="$T/closed"
  mkdir -p "$GC_FG" "$HOME/ws/alpha" "$GC_WT/.pi" "$GC_WT/.agent"; : > "$GC_WT/.agent/result.md"
  : > "$GC_CLOSED"
  printf '{"result":{"panes":[]}}' > "$GC_PANES_FILE"
  sleep 600 </dev/null >/dev/null 2>&1 &
  export GC_SHELL=$!
  cat > "$T/stub/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[]}}';;
  "agent list") printf '%s' "$GC_AGENTS";;
  "pane list") cat "$GC_PANES_FILE";;
  "pane process-info")
    n="$(cat "$GC_FG/$4" 2>/dev/null)"
    if [ -z "$n" ]; then
      jq -n --arg p "$4" --argjson s "$GC_SHELL" '{result:{process_info:{pane_id:$p,shell_pid:$s,foreground_process_group_id:$s,foreground_processes:[{pid:$s,name:"zsh",argv:["/usr/bin/zsh"]}]}}}'
    else
      jq -n --arg p "$4" --arg n "$n" --argjson s "$GC_SHELL" '{result:{process_info:{pane_id:$p,shell_pid:$s,foreground_process_group_id:20,foreground_processes:[{pid:20,name:$n,argv:[$n]}]}}}'
    fi;;
  "pane close") printf 'close %s\n' "$3" >> "$GC_CLOSED";;
  *) exit 1;;
esac
SH
}
_gc_empty_pane() { # <id> <cwd> [label]
  local p
  p="$(jq -c --arg p "$1" --arg c "$2" --arg l "${3:-}" \
    '.result.panes += [{pane_id:$p,cwd:$c,agent_status:"unknown"} + (if $l == "" then {} else {label:$l} end)]' "$GC_PANES_FILE")"
  printf '%s' "$p" > "$GC_PANES_FILE"
}
_gc_empty_done() {
  pkill -P "$GC_SHELL" 2>/dev/null || true; kill "$GC_SHELL" 2>/dev/null || true; wait "$GC_SHELL" 2>/dev/null || true
  rm -rf "$T"
}

test_gc_closes_an_idle_shell_in_a_clean_worktree() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$GC_WT"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "close w1:p1" || { echo "$out"; _gc_empty_done; return 1; }
  assert_contains "$out" "closed empty pane w1:p1 ($GC_WT)" || { _gc_empty_done; return 1; }
  assert_contains "$out" "gc: closed 1 empty panes, kept 0" || { _gc_empty_done; return 1; }
  _gc_empty_done
}
test_gc_keeps_an_idle_shell_over_dirty_work() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$GC_WT"; : > "$GC_WT/wip.txt"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "gc: closed 0 empty panes, kept 1: 1 dirty" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}
test_gc_keeps_an_idle_shell_over_unpushed_commits() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$GC_WT"
  git -C "$GC_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m wip
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "1 dirty" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}
test_gc_keeps_a_service_running_in_a_worktree_pane() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$GC_WT"; printf gadget-server > "$GC_FG/w1:p1"
  local out; out="$(cmd_gc --dry-run 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "  kept pane w1:p1 ($GC_WT): running gadget-server" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}
test_gc_keeps_an_owner_shell_outside_the_worktrees() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$HOME/ws/alpha"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "kept 1: 1 owner shell" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}
test_gc_keeps_a_service_outside_the_worktrees() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$HOME/ws/alpha"; printf widget-proxy > "$GC_FG/w1:p1"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "kept 1: 1 service" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}
test_gc_closes_an_idle_shell_in_a_deleted_directory() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$HOME/.herdr/worktrees/widget/gone (deleted)"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "close w1:p1" || { echo "$out"; _gc_empty_done; return 1; }
  assert_contains "$out" "closed empty pane w1:p1 ($HOME/.herdr/worktrees/widget/gone)" || { _gc_empty_done; return 1; }
  _gc_empty_done
}
test_gc_keeps_a_layout_declared_pane() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$GC_WT" notes
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "kept 1: 1 declared" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}
test_gc_never_touches_a_pane_with_an_agent_and_keeps_a_rex_one() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$GC_WT"; _gc_empty_pane rex/s:1 "$GC_WT"
  local p; p="$(jq -c '.result.panes[0].agent = "pi"' "$GC_PANES_FILE")"; printf '%s' "$p" > "$GC_PANES_FILE"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "gc: closed 0 empty panes, kept 1: 1 unknown" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}
# The reasons are listed as the bash listed its associative array: bash's
# own hash order, pinned here for four of them.
test_gc_idle_pane_dry_run_lists_closes_and_keeps_with_reasons() {
  _gc_empty_fixture
  _gc_empty_pane w1:p1 "$GC_WT"; _gc_empty_pane w1:p2 "$HOME/ws/alpha"
  _gc_empty_pane w1:p3 "$GC_WT" notes; _gc_empty_pane w1:p4 "$HOME/ws/alpha"; printf vim > "$GC_FG/w1:p4"
  _gc_empty_pane w1:p5 "$GC_WT"; printf vim > "$GC_FG/w1:p5"
  local out; out="$(cmd_gc --dry-run 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "  would close empty pane w1:p1 ($GC_WT)" || { echo "$out"; _gc_empty_done; return 1; }
  assert_contains "$out" "  kept pane w1:p2 ($HOME/ws/alpha): owner shell" || { _gc_empty_done; return 1; }
  assert_contains "$out" "gc: would close 1 empty panes, kept 4: 1 owner shell, 1 running vim, 1 service, 1 declared" \
    || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}

# A shell with a background or stopped job ('sleep 100 &', a ^Z'd editor)
# looks bare from the foreground group alone; its children say otherwise.
test_gc_keeps_a_shell_with_a_background_child() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$GC_WT"
  kill "$GC_SHELL" 2>/dev/null || true; wait "$GC_SHELL" 2>/dev/null || true
  /bin/sh -c 'sleep 600 & wait' </dev/null >/dev/null 2>&1 &
  GC_SHELL=$!
  local i; for ((i=0; i<50; i++)); do [ "$(ps -o comm= --ppid "$GC_SHELL")" = sleep ] && break; sleep 0.1; done
  local out; out="$(cmd_gc --dry-run 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "running sleep" || { echo "$out"; _gc_empty_done; return 1; }
  # a shell that is no longer running proves nothing
  pkill -P "$GC_SHELL" 2>/dev/null || true; kill "$GC_SHELL" 2>/dev/null || true; wait "$GC_SHELL" 2>/dev/null || true
  out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "kept 1: 1 unknown" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}
# A deleted directory outside the worker checkouts was the owner's.
test_gc_keeps_a_shell_in_a_deleted_directory_outside_the_worktrees() {
  _gc_empty_fixture; _gc_empty_pane w1:p1 "$HOME/ws/alpha/gone"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_CLOSED")" "" || { _gc_empty_done; return 1; }
  assert_contains "$out" "1 owner shell" || { echo "$out"; _gc_empty_done; return 1; }
  _gc_empty_done
}

# The dry run and the real run go through ONE selection; only the
# final delete differs. A stub docker with an in-use image, an unused image
# and a stopped container's image; build cache on the side.
_gc_docker_stub() {
  _gc_box_fixture
  mkdir -p "$T/dbin"
  export GC_DOCKER_LOG="$T/docker.argv" GC_DOCKER_FAIL=""
  export XDG_STATE_HOME="$HOME/.local/state" XDG_CONFIG_HOME="$HOME/.config" CEL_PROC="$T/proc"
  unset CEL_BOX_DOCKER_KEEP_FILE
  mkdir -p "$CEL_PROC"
  : > "$GC_DOCKER_LOG"
  cat > "$T/dbin/docker" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GC_DOCKER_LOG"
case "$1 $2" in
  "system df")
    [ "$GC_DOCKER_FAIL" = df ] && exit 1
    n="$(wc -l < "${GC_DOCKER_LOG%.argv}.rm" 2>/dev/null || echo 0)"
    printf '{"Type":"Images","Size":"4GB","Reclaimable":"%sGB"}\n' "$(( 3 - n ))"
    printf '%s\n' '{"Type":"Build Cache","Size":"2GB","Reclaimable":"2GB"}' ;;
  "container ls")
    [ "$GC_DOCKER_FAIL" = ls ] && { printf 'Error: daemon hiccup\n' >&2; exit 1; }
    printf '%s\n' live-container stopped-container ;;
  "container inspect")
    case "$3" in
      live-container) printf '[{"Image":"sha256:aaaa"}]\n' ;;
      stopped-container) printf '[{"Image":"sha256:ssss11112222"}]\n' ;;
    esac ;;
  "image ls")
    printf '%s\n' '{"ID":"sha256:aaaa","Repository":"widget","Tag":"live","CreatedAt":"2025-01-01 00:00:00 +0000 UTC","Size":"1GB"}'
    printf '%s\n' '{"ID":"sha256:ssss11112222","Repository":"widget","Tag":"stopped","CreatedAt":"2025-01-01 00:00:00 +0000 UTC","Size":"1GB"}'
    printf '%s\n' '{"ID":"sha256:aaaa","Repository":"widget","Tag":"old","CreatedAt":"2025-01-01 00:00:00 +0000 UTC","Size":"1GB"}'
    printf '%s\n' '{"ID":"sha256:uuuu","Repository":"ghcr.io/example/gadget","Tag":"older","CreatedAt":"2025-01-01 00:00:00 +0000 UTC","Size":"1GB"}'
    printf '%s\n' '{"ID":"sha256:uuuu","Repository":"ghcr.io/example/gadget","Tag":"old","CreatedAt":"2025-01-01 00:00:00 +0000 UTC","Size":"1GB"}' ;;
  "image inspect")
    case "$3" in
      sha256:aaaa) tags='["widget:live","widget:old"]' ;;
      sha256:ssss11112222) tags='["widget:stopped"]' ;;
      sha256:uuuu) tags='["ghcr.io/example/gadget:older","ghcr.io/example/gadget:old"]' ;;
    esac
    printf '[{"Id":"%s","RepoTags":%s,"Size":1000000000,"Config":{"Labels":null}}]\n' "$3" "$tags" ;;
  "image rm")
    [ "$GC_DOCKER_FAIL" = rm ] && { printf 'Error: conflict: unable to remove\n' >&2; exit 1; }
    printf '%s\n' "$3" >> "${GC_DOCKER_LOG%.argv}.rm"; printf 'Deleted: %s\n' "$3" ;;
  "builder prune")
    [ "$GC_DOCKER_FAIL" = builder ] && { printf 'Error: builder broke\n' >&2; exit 1; }
    printf 'Total reclaimed space: 2GB\n' ;;
  *) printf 'Total reclaimed space: 0B\n' ;;
esac
EOS
  chmod +x "$T/dbin/docker"
  export CEL_BOX_DOCKER="$T/dbin/docker"
}

_gc_docker_line() { printf '%s\n' "$1" | grep -o 'box: docker [^,]*' | sed -n 1p | sed 's/ would be freed\| freed//'; }

test_gc_box_docker_dry_run_and_real_run_plan_the_same_selection() {
  _gc_docker_stub
  local dry real
  dry="$(cmd_gc --box --dry-run)"
  assert_eq "$(grep -cE 'image rm|prune' "$GC_DOCKER_LOG")" 0
  # Summed virtual sizes overstate shared layers: an upper bound, said so.
  assert_contains "$dry" "docker up to 3"
  real="$(cmd_gc --box)"
  # The real figure is docker's own: 1 GB of images by df delta + 2 GB cache.
  assert_contains "$real" "box: docker 3"
  case "$real" in *"docker 0 B"*) printf 'real run freed nothing: %s\n' "$real" >&2; return 1;; esac
  rm -rf "$T"
}

# A tag in use keeps its whole image ID; an ID with two unused tags is removed once.
test_gc_box_docker_decides_keep_per_image_id_and_dedupes() {
  _gc_docker_stub
  cmd_gc --box >/dev/null
  assert_eq "$(grep -c 'image rm' "$GC_DOCKER_LOG")" 1
  assert_eq "$(grep 'image rm' "$GC_DOCKER_LOG")" "image rm sha256:uuuu"
  rm -rf "$T"
}

# An unknown in-use list is not an empty one.
test_gc_box_docker_aborts_when_container_listing_fails() {
  _gc_docker_stub
  GC_DOCKER_FAIL=ls
  local out rc=0
  out="$(cmd_gc --box 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { printf 'exit 0 with an unknown in-use list\n' >&2; return 1; }
  assert_contains "$out" "daemon hiccup"
  assert_eq "$(grep -cE 'image rm|prune' "$GC_DOCKER_LOG")" 0
  rm -rf "$T"
}

test_gc_box_docker_real_run_prunes_unused_and_never_in_use() {
  _gc_docker_stub
  cmd_gc --box >/dev/null
  assert_contains "$(grep 'image rm' "$GC_DOCKER_LOG")" uuuu
  assert_contains "$(cat "$GC_DOCKER_LOG")" "builder prune"
  case "$(grep 'image rm' "$GC_DOCKER_LOG")" in
    *aaaa*|*ssss*) printf 'removed an in-use image\n' >&2; return 1;;
  esac
  case "$(cat "$GC_DOCKER_LOG")" in *volume*|*"container prune"*) printf 'touched volumes/containers\n' >&2; return 1;; esac
  rm -rf "$T"
}

test_gc_box_docker_failure_warns_with_the_error_and_exits_nonzero() {
  _gc_docker_stub
  GC_DOCKER_FAIL=builder
  local out rc=0
  out="$(cmd_gc --box 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { printf 'exit 0 on a failed docker delete\n' >&2; return 1; }
  assert_contains "$out" "builder broke"
  rm -rf "$T"
}

# THE FOLDER IS GONE, THE PR IS NOT. When a review checkout is removed herdr
# reports the pane's cwd with a literal ` (deleted)` suffix; the repo must
# come from the declared url or the clone's origin, never that cwd.
_gc_deleted_reviewer_fixture() {
  _gc_reviewer_fixture
  printf 'name: demo\n' > "$T/ws/workspace.yaml"
  git -C "$T/ws/repos/widget" init -q
  git -C "$T/ws/repos/widget" remote add origin git@github.com:acme/widget.git
  reviewers_write '[]'
  export GC_GH="$T/gh" GC_MAIL="$T/mail"; : > "$GC_GH"; : > "$GC_MAIL"
  # a send fails while $T/mail-fails exists
  _gc_rv_stub 'cmd_inbox() { printf "%s\n" "$*" >> "$GC_MAIL"; [ ! -e "$GC_T/mail-fails" ]; }'
}

_gc_deleted_reviewer_agents() {
  jq -n --arg c "${XDG_STATE_HOME:-$HOME/.local/state}/cel/reviews/widget-pr-41 (deleted)" \
    '{result:{agents:[{pane_id:"w1:p5",name:"widget-pr-41-review",cwd:$c,agent_status:"idle"}]}}'
}

test_gc_closes_an_idle_reviewer_of_a_merged_pr_whose_folder_is_deleted() {
  _gc_deleted_reviewer_fixture
  _gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" "close w1:p5"
  assert_contains "$(cat "$GC_GH")" "--repo acme/widget"
  rm -rf "$T"
}

test_gc_keeps_a_deleted_folder_reviewer_whose_pr_is_open() {
  _gc_deleted_reviewer_fixture
  GC_PR_STATE=OPEN
  _gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_find "$T/ws" widget 41 | jq -r .pane)" w1:p5
  rm -rf "$T"
}

test_gc_keeps_an_unreadable_deleted_folder_reviewer_with_one_warning() {
  _gc_deleted_reviewer_fixture
  GC_PR_STATE=UNKNOWN
  local out; out="$(_gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" 2>&1)"
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(printf '%s\n' "$out" | grep -c UNKNOWN)" 1
  assert_contains "$out" "widget#41"
  case "$out" in *"(deleted)"*) printf 'warning names the deleted suffix: %s\n' "$out"; return 1;; esac
  assert_eq "$(cat "$GC_MAIL")" ""
  rm -rf "$T"
}

# A HERDR REVIEWER OF A FORGEJO REPO is judged by Forgejo (forge_pr_view as
# the workspace), never gh, whose mirror numbers other PRs the same: merged or
# closed closes it; open, unreadable, or an answer naming another repository
# or PR keeps it (UNKNOWN for the last three).
_gc_forgejo_reviewer_fixture() {
  _gc_deleted_reviewer_fixture
  printf 'name: demo\nrepos:\n  - name: widget\n    url: git@forgejo.example:acme/widget.git\n    forge: forgejo\n    host: http://forgejo.example\n' > "$T/ws/workspace.yaml"
  git -C "$T/ws/repos/widget" remote set-url origin git@forgejo.example:acme/widget.git
  export GC_FJ="$T/fj" GC_FJ_URL="" GC_FJ_NUMBER=""; : > "$GC_FJ"
  _gc_rv_stub 'forge_pr_view() {
  printf "%s\n" "$*" >> "$GC_FJ"
  [ "$GC_PR_STATE" != UNKNOWN ] || return 1
  jq -nc --arg s "$(printf "%s" "$GC_PR_STATE" | tr "A-Z" "a-z")" --argjson n "${GC_FJ_NUMBER:-41}" \
    --arg u "${GC_FJ_URL:-http://forgejo.example/acme/widget/pulls/41}" \
    "{number:\$n, state:\$s, head_sha:\"1111111111111111111111111111111111111111\", head_ref:\"feature\", url:\$u}"
}'
}

test_gc_herdr_reviewer_of_a_forgejo_repo_is_judged_by_forgejo() {
  local c state url num want out
  for c in 'MERGED|||close' 'CLOSED|||close' 'OPEN|||kept' 'UNKNOWN|||unknown' \
    'MERGED|http://forgejo.example/other/widget/pulls/41||unknown' 'MERGED||42|unknown'; do
    IFS='|' read -r state url num want <<< "$c"
    _gc_forgejo_reviewer_fixture
    GC_PR_STATE="$state" GC_FJ_URL="$url" GC_FJ_NUMBER="$num"
    out="$(_gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" 2>&1)"
    assert_eq "$(cat "$GC_GH")" "" || { echo "$c: gh was asked"; rm -rf "$T"; return 1; }
    assert_eq "$(sort -u "$GC_FJ")" "$T/ws widget 41" || { echo "$c"; rm -rf "$T"; return 1; }
    case "$want" in
      close) assert_eq "$(cat "$GC_SINK")" "close w1:p5" || { echo "$c: $out"; rm -rf "$T"; return 1; } ;;
      *) assert_eq "$(cat "$GC_SINK")" "" || { echo "$c: $out"; rm -rf "$T"; return 1; }
         assert_eq "$(reviewers_find "$T/ws" widget 41 | jq -r .pane)" w1:p5 || { echo "$c"; rm -rf "$T"; return 1; } ;;
    esac
    if [ "$want" = unknown ]; then assert_contains "$out" "UNKNOWN: cannot read the state of widget#41" || { rm -rf "$T"; return 1; }; fi
    rm -rf "$T"
  done
}

# A REPO NO WORKSPACE RESOLVES IS NEVER ASKED OF GITHUB BY NAME. A declared
# `forge: forgejo` whose lookup fails (an ssh alias with no `host:`), an
# undeclared non-GitHub url, or a reviewer whose workspace is not registered
# is UNKNOWN, kept: GitHub's same-named repo - the old mirror of a repo that
# moved - numbers other PRs the same, and its merged #41 would close the
# reviewer of an open Forgejo #41.
test_gc_unresolved_repo_reviewer_is_kept_and_gh_is_never_asked() {
  local yaml out
  for yaml in $'name: demo\nrepos:\n  - name: widget\n    url: git@forgejo-alias:acme/widget.git\n    forge: forgejo\n' \
    $'name: demo\nrepos:\n  - name: widget\n    url: git@forgejo.example:acme/widget.git\n' unregistered; do
    _gc_forgejo_reviewer_fixture
    if [ "$yaml" = unregistered ]; then printf '' > "$CEL_REGISTRY"
    else printf '%s' "$yaml" > "$T/ws/workspace.yaml"; fi
    GC_PR_STATE=MERGED
    out="$(_gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" 2>&1)"
    assert_eq "$(cat "$GC_GH")" "" || { echo "gh was asked: $(cat "$GC_GH")"; rm -rf "$T"; return 1; }
    assert_eq "$(cat "$GC_FJ")" "" || { rm -rf "$T"; return 1; }
    assert_eq "$(cat "$GC_SINK")" "" || { echo "$out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "UNKNOWN: cannot read the state of widget#41" || { rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}

# Kept as UNKNOWN for a day is a thing root should hear about - once, not on
# every tick after it.
test_gc_reports_a_reviewer_unknown_for_a_day_to_root_once() {
  _gc_deleted_reviewer_fixture
  GC_PR_STATE=UNKNOWN
  mkdir -p "${XDG_STATE_HOME:-$HOME/.local/state}/cel"
  jq -n --argjson t "$(( $(date +%s) - 90000 ))" '{"w1:p5 widget#41":{since:$t}}' \
    > "${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-reviewer-unknown.json"
  _gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" >/dev/null 2>&1
  _gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" >/dev/null 2>&1
  assert_eq "$(grep -c . "$GC_MAIL")" 1
  assert_contains "$(cat "$GC_MAIL")" "--kind blocked"
  assert_contains "$(cat "$GC_MAIL")" "w1:p5"
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}

# A pane id herdr has reused is somebody else's reviewer: its UNKNOWN clock
# must not be inherited.
test_gc_unknown_clock_is_keyed_by_pane_and_reviewer() {
  _gc_deleted_reviewer_fixture
  GC_PR_STATE=UNKNOWN
  mkdir -p "${XDG_STATE_HOME:-$HOME/.local/state}/cel"
  jq -n --argjson t "$(( $(date +%s) - 90000 ))" '{"w1:p5 gadget#9":{since:$t}, "w1:p5":{since:$t}}' \
    > "${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-reviewer-unknown.json"
  _gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" >/dev/null 2>&1
  assert_eq "$(cat "$GC_MAIL")" ""
  rm -rf "$T"
}

# A report that did not go out was not made: the next tick tries again.
test_gc_unknown_report_retries_when_the_send_fails() {
  _gc_deleted_reviewer_fixture
  GC_PR_STATE=UNKNOWN
  mkdir -p "${XDG_STATE_HOME:-$HOME/.local/state}/cel"
  jq -n --argjson t "$(( $(date +%s) - 90000 ))" '{"w1:p5 widget#41":{since:$t}}' \
    > "${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-reviewer-unknown.json"
  : > "$T/mail-fails"
  _gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" >/dev/null 2>&1
  rm -f "$T/mail-fails"
  _gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" >/dev/null 2>&1
  _gc_rv_gc 0 "$(_gc_deleted_reviewer_agents)" >/dev/null 2>&1
  assert_eq "$(grep -c . "$GC_MAIL")" 2
  rm -rf "$T"
}

# ------------------------------------- a live reviewer keeps its checkout
# A review checkout is never deleted while its reviewer is mid-review.
# Liveness is asked of the herdr roster AT THE MOMENT OF DELETION,
# never of the reviewer registry: a row can name a pane id that is gone while
# a newer pane for the same PR is working in the very same directory.
_gc_live_checkout_fixture() { # what herdr lists once gc has read its roster comes from GC_ROSTER
  _gc_reviewer_fixture
  export CEL_REVIEW_DIR="$T/reviews"
  CO="$T/reviews/widget-pr-71"; mkdir -p "$CO/src"; : > "$CO/src/file"
  reviewers_record "$T/ws" widget 71 w1:p3 widget-pr-71-review "$CO" "" ""
  GC_ROSTER='{"result":{"agents":[]}}'
}

test_gc_keeps_a_checkout_a_live_pane_is_standing_in_though_its_row_pane_is_gone() {
  _gc_live_checkout_fixture
  GC_ROSTER="$(jq -nc --arg c "$CO/src" \
    '{result:{agents:[{pane_id:"w1:p9",name:"widget-pr-71-review",cwd:$c,agent_status:"working"}]}}')"
  _gc_rv_gc 0 '{"result":{"agents":[]}}' "$GC_ROSTER" >/dev/null 2>&1
  [ -e "$CO/src/file" ] || { echo "a live reviewer's checkout was deleted"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_gc_releases_the_checkout_once_no_pane_stands_in_it() {
  _gc_live_checkout_fixture
  _gc_rv_gc 0 '{"result":{"agents":[]}}' "$GC_ROSTER" >/dev/null 2>&1
  [ ! -e "$CO" ] || { echo "an orphaned checkout survived gc"; rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_rows | jq -r length)" 0
  rm -rf "$T"
}

# A relaunch for the same PR never drops a directory a live pane stands in.
test_relaunch_never_deletes_a_checkout_a_live_pane_stands_in() {
  _gc_live_checkout_fixture
  GC_ROSTER="$(jq -nc --arg c "$CO (deleted)" \
    '{result:{agents:[{pane_id:"w1:p9",name:"someone",cwd:$c,agent_status:"working"}]}}')"
  printf '%s' "$GC_ROSTER" > "$T/agents.json"
  assert_fails reviewer_checkout_make "$T/nope" widget 71 deadbeef
  [ -e "$CO/src/file" ] || { echo "a relaunch deleted a live checkout"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A roster reply that parses but is not a roster must not
# read as "nobody here", and an adopted row (no checkout field) still has its
# checkout released once its pane is gone.
test_a_malformed_roster_keeps_the_checkout() {
  _gc_live_checkout_fixture
  GC_ROSTER='{"oops":true}'
  _gc_rv_gc 0 '{"result":{"agents":[]}}' "$GC_ROSTER" >/dev/null 2>&1
  [ -e "$CO/src/file" ] || { echo "deleted on an unreadable roster"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_an_adopted_rows_checkout_is_released_when_its_pane_is_gone() {
  _gc_live_checkout_fixture
  reviewers_record "$T/ws" widget 71 w1:p3 widget-pr-71-review
  _gc_rv_gc 0 '{"result":{"agents":[]}}' "$GC_ROSTER" >/dev/null 2>&1
  [ ! -e "$CO" ] || { echo "an adopted reviewer's checkout outlived it"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE PROCESS TABLE `cel gc` judges worktrees and review checkouts by is read
# by the runtime itself (rust/crates/cel-gc/src/procs.rs, cel-proc/src/
# procfs.rs): its rules - who may be unreadable, what an smbd occupies - are
# cargo-tested there and driven outside-in above and in
# tests/gc-review-checkouts.test.sh. What stays bash is the liveness the reap
# asks (_gc_alive), shown on one fake pid.
_gc_fake_proc() { # <comm> [state] - one fake pid
  eval "_gc_state_of() { printf '%s' '${2:-S}'; }"
  _gc_pid_exists() { return 0; }
  eval "_gc_task_states() { printf '%s\n' '${2:-S}'; }"
}
# A thread-group leader that called pthread_exit shows Z while its other
# threads still run: the process is live.
test_gc_zombie_leader_with_a_running_thread_is_alive() {
  _gc_fake_proc herdr-core Z
  _gc_task_states() { printf '%s\n' Z S; }
  _gc_alive 999001 || { echo "zombie leader with a live thread reported dead"; return 1; }
  _gc_task_states() { printf '%s\n' Z X Z; }
  _gc_alive 999001 && { echo "zombie with only dead threads reported alive"; return 1; }
  return 0
}
test_gc_a_real_zombie_leader_with_a_live_thread_is_alive() {
  command -v python3 >/dev/null || return 0
  python3 -c 'import threading,time,ctypes
threading.Thread(target=time.sleep,args=(5,)).start()
ctypes.CDLL(None).pthread_exit(None)' & local p=$! i s=""
  for ((i=0; i<50; i++)); do s="$(_gc_state_of "$p")"; [ "$s" = Z ] && break; sleep 0.1; done
  [ "$s" = Z ] || { kill "$p"; echo "leader never became Z (state $s)"; return 1; }
  local rc=0; _gc_alive "$p" || rc=$?
  kill "$p" 2>/dev/null; wait "$p" 2>/dev/null || true
  [ "$rc" -eq 0 ] || { echo "real zombie leader $p with a live thread reported dead"; return 1; }
}
# A pid that still exists but whose state cannot be read is kept (fail
# closed); a pid that is gone is dead.
test_gc_unreadable_state_of_an_existing_pid_is_alive() {
  _gc_fake_proc herdr-core
  _gc_state_of() { return 1; }
  _gc_alive 999001 || { echo "existing pid with unreadable state reported dead"; return 1; }
  _gc_pid_exists() { return 1; }
  _gc_alive 999001 && { echo "gone pid reported alive"; return 1; }
  return 0
}
# A SAMBA SERVER is an own-uid process (smbd forks one per client, running as
# the connecting user) whose cwd and fd table are unreadable. It may hold files
# open anywhere under what it exports, and nowhere else: so `cel gc` lets it
# occupy every exported path - a worktree inside, equal to, or containing one
# is kept - and nothing else. Unknown exports keep everything. The shares are
# named in bash, which `cel gc` asks through the bridge (gc_bridge_samba_shares).
_gc_smb_fixture() { # -> T with share at $T/srv/share, smb.conf stubs
  T="$(mktemp -d)"; mkdir -p "$T/srv/share/wt" "$T/srv/other" "$T/link-target"
  ln -s "$T/link-target" "$T/srv/linked"
  eval "_gc_testparm() { printf '[global]\n\tworkgroup = WG\n\n[s1]\n\tpath = %s\n\tread only = No\n\n[s2]\n\tpath = %s\n' '$T/srv/share' '$T/srv/linked'; }"
  eval "_gc_smb_conf() { printf '%s' '$T/none.conf'; }"
  # usershares: disabled, in a directory of the fixture's own
  mkdir -p "$T/us"; GC_US_MAX=0
  eval "_gc_testparm_param() { case \"\$1\" in 'usershare path') printf '%s' '$T/us';; 'usershare max shares') printf '%s' \"\$GC_US_MAX\";; *) return 1;; esac; }"
  _gc_pw_home() { printf '%s' /home/pw-owner; }
}
# 0 when an smbd would keep <dir>: inside, equal to or containing a share
# named afresh - or the shares cannot be named.
_gc_smb_occupied() { # <dir>
  local s shares
  shares="$(gc_bridge_samba_shares)" || return 0
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    case "$s" in / | "$1" | "$1"/*) return 0 ;; esac
    case "$1" in "$s"/*) return 0 ;; esac
  done <<< "$shares"
  return 1
}
# A header may carry text after its `]`; a line that is neither a comment,
# a header nor key = value makes the list unknown.
test_gc_smb_share_paths_headers_with_trailing_text() {
  local out
  out="$(printf '[global]\n[a]\n path=/srv/a\n[b] ; note\n path=/srv/b\n[c]#x\n path=/srv/c\n' | _gc_smb_share_paths)" \
    || { echo "valid conf failed"; return 1; }
  assert_eq "$out" $'/srv/a\n/srv/b\n/srv/c'
  assert_fails eval "printf '[a]\n path=/srv/a\nstray words\n' | _gc_smb_share_paths >/dev/null"
}
# [homes] is the passwd home, as Samba reads it - not $HOME.
test_gc_smb_homes_is_the_passwd_home() {
  _gc_pw_home() { printf '%s' /home/pw-owner; }
  assert_eq "$(printf '[homes]\n browseable = no\n' | HOME=/elsewhere _gc_smb_share_paths)" /home/pw-owner
}
# `net usershare` exports are not in smb.conf: each file's path= is a share;
# a file that cannot be read or parsed, or an unlistable directory while
# usershares are enabled, keeps everything.
test_gc_smbd_occupies_usershares() {
  _gc_smb_fixture
  printf '#VERSION 2\npath=%s\ncomment=\n' "$T/srv/other" > "$T/us/one"
  _gc_smb_occupied "$T/srv/other" || { echo "usershare not occupied"; return 1; }
  _gc_smb_occupied "$T/link-target/y" || { echo "smb.conf share lost beside usershares"; return 1; }
  printf 'comment=no path\n' > "$T/us/two"
  _gc_smb_occupied "$T/elsewhere" || { echo "usershare without a path did not keep everything"; return 1; }
  rm -f "$T/us/two"
  if [ "$(id -u)" -ne 0 ]; then
    printf 'path=/x\n' > "$T/us/three"; chmod 000 "$T/us/three"
    _gc_smb_occupied "$T/elsewhere" || { echo "unreadable usershare did not keep everything"; return 1; }
    rm -f "$T/us/three"
    rm -f "$T/us/one"; chmod 000 "$T/us"
    _gc_smb_occupied "$T/elsewhere" && { chmod 755 "$T/us"; echo "unlistable dir with usershares disabled vetoed"; return 1; }
    GC_US_MAX=100
    _gc_smb_occupied "$T/elsewhere" || { chmod 755 "$T/us"; echo "unlistable dir with usershares enabled did not keep everything"; return 1; }
    chmod 755 "$T/us"
  fi
  rm -rf "$T"
}
# The live check right before a removal asks the bridge again, and it names
# the shares afresh - whatever the shell already read: a share added since
# the sweep's first read is seen.
test_gc_live_recheck_rereads_the_shares() {
  _gc_smb_fixture
  _gc_samba_shares || { echo "the shares were not named"; return 1; }
  _gc_smb_occupied "$T/srv/other" && { echo "outside path occupied"; return 1; }
  printf 'path=%s\n' "$T/srv/other" > "$T/us/late"
  _gc_smb_occupied "$T/srv/other" || { echo "live recheck used the cached share list"; return 1; }
  rm -rf "$T"
}
test_gc_smbd_occupies_only_exported_paths() {
  _gc_smb_fixture
  _gc_smb_occupied "$T/srv/share/wt" || { echo "worktree inside a share removable"; return 1; }
  _gc_smb_occupied "$T/srv/share" || { echo "worktree equal to a share removable"; return 1; }
  _gc_smb_occupied "$T/srv" || { echo "worktree containing a share removable"; return 1; }
  _gc_smb_occupied "$T/link-target/x" || { echo "symlinked share not resolved"; return 1; }
  _gc_smb_occupied "$T/srv/other" && { echo "worktree outside every share vetoed"; return 1; }
  _gc_smb_occupied "$T/srv/share-wt" && { echo "sibling with a share's prefix vetoed"; return 1; }
  rm -rf "$T"
}
test_gc_smbd_with_unknown_shares_keeps_everything() {
  _gc_smb_fixture
  _gc_testparm() { return 1; }
  _gc_smb_occupied "$T/srv/other" || { echo "unknown share list did not keep everything"; return 1; }
  # A path Samba substitutes per connection names no fixed directory.
  _gc_testparm() { printf '[s]\n\tpath = /srv/%%U\n'; }
  _gc_smb_occupied "$T/srv/other" || { echo "macro share path did not keep everything"; return 1; }
  _gc_testparm() { printf '[s]\n\tread only = No\n'; }
  _gc_smb_occupied "$T/srv/other" || { echo "share without a path did not keep everything"; return 1; }
  rm -rf "$T"
}
test_gc_smbd_shares_fall_back_to_smb_conf_and_includes() {
  _gc_smb_fixture
  _gc_testparm() { return 1; }
  printf '[global]\n  workgroup = WG\n  include = %s\n' "$T/inc.conf" > "$T/smb.conf"
  printf '; comment\n[s1]\n  Path = %s\n' "$T/srv/share" > "$T/inc.conf"
  eval "_gc_smb_conf() { printf '%s' '$T/smb.conf'; }"
  _gc_smb_occupied "$T/srv/other" && { echo "smb.conf fallback not used"; return 1; }
  _gc_smb_occupied "$T/srv/share/wt" || { echo "share from an include not occupied"; return 1; }
  rm -f "$T/inc.conf"
  _gc_smb_occupied "$T/srv/other" || { echo "unreadable include did not keep everything"; return 1; }
  rm -rf "$T"
}
# The reap wait is bounded: a pid whose state stays unreadable is waited
# for the grace, then reported still alive (kept), never looped on forever.
test_gc_reap_wait_on_an_unreadable_pid_is_bounded() {
  agent_get() { printf int; }
  kill() { return 0; }
  _gc_state_of() { return 1; }
  _gc_pid_exists() { return 0; }
  local rc=0 start=$SECONDS
  CEL_GC_GRACE=1 _gc_reap_signal 999001 pi || rc=$?
  unset -f kill
  [ "$rc" -eq 1 ] || { echo "unreadable pid reported reaped (rc=$rc)"; return 1; }
  [ $((SECONDS-start)) -le 5 ] || { echo "reap wait took $((SECONDS-start))s"; return 1; }
}

# ------------------------------------- finished reviewers
# A reviewer whose approval (`cel solo review`, .cel/solo-reviews.json) is
# for the PR's current head is done once quiet for the window - on facts.
_gc_rv_fixture() { # <review-head> <pr-head>; verdict from GC_VERDICT (default approved)
  _gc_reviewer_fixture
  export CEL_GC_REVIEWER_STOP_STATE="$T/rv-stop.json" CEL_TESTING=1
  GC_WS="$T/workspace"; mkdir -p "$GC_WS/.cel"
  registry_add demo "$GC_WS" ""
  jq -n --arg v "${GC_VERDICT:-approved}" --arg h "$1" \
    '{"widget#71": {verdict:$v, by:"widget-pr-71-review", head:$h, at:"2026-01-01T00:00:00Z"}}' > "$GC_WS/.cel/solo-reviews.json"
  GC_PR_HEAD="$2" GC_PR_STATE=OPEN GC_REVIEW_STATUS=done
}
_gc_rv_run() { # <minutes> [stop minutes, default 30] -> observes at t0, then t0+minutes
  CEL_GC_NOW=1000 CEL_GC_REVIEWER_STOP_MIN="${2-30}" _gc_rv_gc 0 >/dev/null 2>&1
  CEL_GC_NOW=$((1000 + $1 * 60)) CEL_GC_REVIEWER_STOP_MIN="${2-30}" _gc_rv_gc 0 2>&1
}

test_gc_closes_a_finished_reviewer_whose_verdict_is_for_the_current_head() {
  _gc_rv_fixture aaa111 aaa111
  _gc_rv_stub 'reviewer_checkout_release() { printf "release %s\n" "$2" >> "$GC_SINK"; }'
  local out; out="$(_gc_rv_run 30)"
  assert_eq "$(cat "$GC_SINK")" "close w1:p3"
  assert_contains "$out" "verdict recorded"
  assert_eq "$(reviewers_rows | jq -r length)" 0
  rm -rf "$T"
}

# An extra reviewer (--focus) is finished by ITS verdict, in its own slot -
# the plain reviewer's approval of the same head is not its review.
test_gc_closes_a_finished_extra_reviewer_on_its_own_verdict_only() {
  _gc_rv_fixture aaa111 aaa111
  reviewers_write "$(reviewers_rows | jq 'map(.focus = "security" | .agent = "widget-pr-71-review-security")')"
  _gc_reviewer_agents() {
    jq -n --arg s "$GC_REVIEW_STATUS" \
      '{result:{agents:[{pane_id:"w1:p3",name:"widget-pr-71-review-security",cwd:"/w/reviews/widget-pr-71-review-security",agent_status:$s}]}}'
  }
  _gc_rv_stub 'reviewer_checkout_release() { printf "release %s %s\n" "$2" "${4:-}" >> "$GC_SINK"; }'
  _gc_rv_run 60 >/dev/null
  assert_eq "$(cat "$GC_SINK")" "" || { echo "closed on the plain reviewer's approval"; rm -rf "$T"; return 1; }
  jq '."widget#71/review-security" = {verdict:"approved", by:"widget-pr-71-review-security", head:"aaa111", at:"2026-01-01T00:00:00Z"}' \
    "$GC_WS/.cel/solo-reviews.json" > "$T/v" && mv "$T/v" "$GC_WS/.cel/solo-reviews.json"
  rm -f "$CEL_GC_REVIEWER_STOP_STATE"
  local out; out="$(_gc_rv_run 30)"
  assert_eq "$(cat "$GC_SINK")" "close w1:p3" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "closed the security reviewer for widget#71" || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_rows | jq -r length)" 0
  rm -rf "$T"
}

# A QA AGENT'S RETIREMENT TAKES ITS PREVIEW WITH IT. Closed as finished (its
# own approval of the current head) or because its PR merged, the pane goes,
# its `cel preview --qa` server is stopped and that preview's checkout, data
# and record removed, and its own checkout released - nothing it ran is left.
_gc_qa_fixture() {
  _gc_rv_fixture aaa111 aaa111
  export CEL_SERVE_STATE="$T/state"
  QA_CO="$T/reviews/widget-pr-71-qa-browser" QA_PV="$T/ws/.cel/previews/preview-widget-pr71-qa-browser"
  mkdir -p "$QA_CO" "$QA_PV" "$QA_PV.state/data" "$CEL_SERVE_STATE/previews"
  reviewers_write "$(reviewers_rows | jq --arg co "$QA_CO" 'map(.focus = "browser" | .kind = "qa" | .agent = "widget-pr-71-qa-browser" | .checkout = $co)')"
  jq -n --arg wt "$QA_PV" --arg rd "$T/ws/repos/widget" \
    '{name:"preview-widget-pr71-qa-browser", repo:"widget", pr:71, qa:"browser", head:"aaa111", repodir:$rd, worktree:$wt}' \
    > "$CEL_SERVE_STATE/previews/preview-widget-pr71-qa-browser.json"
  printf '{"name":"preview-widget-pr71-qa-browser"}' > "$CEL_SERVE_STATE/preview-widget-pr71-qa-browser.json"
  _gc_rv_stub 'serve_stop() { printf "serve-stop %s\n" "$1" >> "$GC_SINK"; rm -f "$CEL_SERVE_STATE/$1.json"; }
rex_reviewer_checkout_preserved() { return 1; }'
  _gc_reviewer_agents() {
    jq -n --arg s "$GC_REVIEW_STATUS" --arg c "$QA_CO" \
      '{result:{agents:[{pane_id:"w1:p3",name:"widget-pr-71-qa-browser",cwd:$c,agent_status:$s}]}}'
  }
  # once its pane is closed nobody stands in its checkout
  GC_LATER_ROSTER='{"result":{"agents":[]}}'
}
_gc_qa_gone() { # -> 0 when the pane, the preview and both checkouts are gone
  assert_contains "$(cat "$GC_SINK")" "close w1:p3" || return 1
  assert_contains "$(cat "$GC_SINK")" "serve-stop preview-widget-pr71-qa-browser" || { echo "the qa preview's server was not stopped"; return 1; }
  [ ! -e "$QA_PV" ] || { echo "the qa preview's checkout outlived its agent"; return 1; }
  [ ! -e "$CEL_SERVE_STATE/previews/preview-widget-pr71-qa-browser.json" ] || { echo "the qa preview's record outlived its agent"; return 1; }
  [ ! -e "$QA_CO" ] || { echo "the qa agent's checkout outlived it"; return 1; }
  assert_eq "$(reviewers_rows | jq -r length)" 0
}
test_gc_retiring_a_qa_agent_stops_its_preview_and_removes_its_checkouts() {
  # finished: its own approval of the current head, quiet for the window
  _gc_qa_fixture
  jq '."widget#71/qa-browser" = {verdict:"approved", by:"widget-pr-71-qa-browser", head:"aaa111", at:"2026-01-01T00:00:00Z", evidence:[]}' \
    "$GC_WS/.cel/solo-reviews.json" > "$T/v" && mv "$T/v" "$GC_WS/.cel/solo-reviews.json"
  local out; out="$(_gc_rv_run 30)"
  _gc_qa_gone || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "closed the browser QA agent for widget#71" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "preview stopped, checkout removed" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  # its PR merged
  _gc_qa_fixture
  GC_PR_STATE=MERGED
  out="$(_gc_rv_gc 0 2>&1)"
  _gc_qa_gone || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
  # blocked is not finished: it waits for whatever stopped it
  _gc_qa_fixture
  jq '."widget#71/qa-browser" = {verdict:"blocked", by:"widget-pr-71-qa-browser", head:"aaa111", at:"2026-01-01T00:00:00Z", note:"no preview"}' \
    "$GC_WS/.cel/solo-reviews.json" > "$T/v" && mv "$T/v" "$GC_WS/.cel/solo-reviews.json"
  _gc_rv_run 60 >/dev/null
  assert_eq "$(cat "$GC_SINK")" "" || { echo "closed a blocked QA agent"; rm -rf "$T"; return 1; }
  [ -e "$QA_PV" ] || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  # a Rex QA agent, retired natively: its preview and checkout go the same way
  _gc_qa_fixture
  local rp='rex/session:fixture/block:fixture'
  reviewers_write "$(reviewers_rows | jq --arg p "$rp" 'map(.pane = $p | .backend = "rex")')"
  _gc_rv_stub 'rex_reviewer_retire() { printf "{\"status\":\"retired\",\"reason\":\"runtime_exited_session_absent_evidence_preserved\"}\n"; }'
  out="$(_gc_rv_gc 0 "$(_gc_reviewer_agents | jq --arg p "$rp" '.result.agents[0] |= (.pane_id = $p | .backend = "rex")')" 2>&1)"
  assert_contains "$out" "retired native browser QA agent for widget#71" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$GC_SINK")" "serve-stop preview-widget-pr71-qa-browser" || { echo "the Rex QA agent's preview was not stopped"; rm -rf "$T"; return 1; }
  [ ! -e "$QA_PV" ] && [ ! -e "$QA_CO" ] || { echo "the Rex QA agent's checkouts outlived it"; rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_rows | jq -r length)" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_gc_waits_out_the_reviewer_window() {
  _gc_rv_fixture aaa111 aaa111
  _gc_rv_run 29 >/dev/null
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}

test_gc_keeps_a_reviewer_whose_verdict_is_for_an_older_head() {
  _gc_rv_fixture aaa111 bbb222
  _gc_rv_run 60 >/dev/null
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_rows | jq -r length)" 1
  rm -rf "$T"
}

test_gc_keeps_a_working_reviewer_with_a_recorded_verdict() {
  _gc_rv_fixture aaa111 aaa111
  GC_REVIEW_STATUS=working
  _gc_rv_run 60 >/dev/null
  assert_eq "$(cat "$GC_SINK")" ""
  rm -rf "$T"
}

# gc.reviewer_stop_minutes, 30 when unset, drops to 5 under memory pressure.
test_gc_reviewer_minutes_drop_under_pressure() {
  export CEL_CONFIG_FILE=/nonexistent
  _gc_rv_fixture aaa111 aaa111
  _gc_rv_run 29 '' >/dev/null
  assert_eq "$(cat "$GC_SINK")" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  _gc_rv_fixture aaa111 aaa111
  _gc_rv_stub 'boxguard_pressure() { return 0; }'
  _gc_rv_run 5 '' >/dev/null
  assert_eq "$(cat "$GC_SINK")" "close w1:p3" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CHANGES verdict means the reviewer is waiting on the
# author's re-push - closing it would leave "pushed - re-review" with nobody.
test_gc_keeps_a_reviewer_whose_verdict_is_changes_even_for_the_current_head() {
  GC_VERDICT=changes _gc_rv_fixture aaa111 aaa111
  _gc_rv_run 60 >/dev/null
  assert_eq "$(cat "$GC_SINK")" ""
  assert_eq "$(reviewers_rows | jq -r length)" 1
  rm -rf "$T"
}

# ----------------------------------- retirement ownership
# The root is proven by exact pid/birth/pane/role; the only widening is a declared
# helper (agents.yaml `owned_children`) that is a DIRECT child of that root,
# born after it, in the same pane, with the exact declared argv.
_gc_claude_fixture() { # <child-kind: mcp|other|wrongscript|elsewhere|grandchild|none>
  _gc_managed_fixture
  GC_UPTIME=10000
  CEL_MANIFEST="$T/agents.yaml"
  cat > "$CEL_MANIFEST" <<'YML'
agents:
  claude:
    role_injection: {strategy: append_flag_file, flag: --append-system-prompt-file}
    owned_children:
      - {argv0: node, argv_suffix: /.hindsight/coding-agents/dist/mcp-server.js}
YML
  printf 'reviewer role\n' > "$GC_WS/.cel/role-reviewer.md"
  mkdir -p "$T/bin" "$HOME/.hindsight/coding-agents/dist"
  cp "$(command -v bash)" "$T/bin/claude"
  cp "$(command -v bash)" "$T/bin/node"
  cp "$(command -v bash)" "$T/bin/vite"
  printf 'read -r x <> "$T_BLK"\n' > "$HOME/.hindsight/coding-agents/dist/mcp-server.js"
  printf 'read -r x <> "$T_BLK"\n' > "$T/preview.js"
  mkfifo "$T/blk"
  # The runtime blocks in `wait` (no stray child of its own): the only
  # children are the ones a case creates on purpose.
  case "$1" in
    mcp)         printf '"$T_BIN/node" "$T_MCP" &\nwait\n' > "$T/agent.sh" ;;
    other)       printf '"$T_BIN/vite" "$T_PREVIEW" &\nwait\n' > "$T/agent.sh" ;;
    wrongscript) printf '"$T_BIN/node" "$T_PREVIEW" &\nwait\n' > "$T/agent.sh" ;;
    elsewhere)   mkdir -p "$T/.hindsight/coding-agents/dist"
                 printf 'read -r x <> "$T_BLK"\n' > "$T/.hindsight/coding-agents/dist/mcp-server.js"
                 printf '"$T_BIN/node" "$T/.hindsight/coding-agents/dist/mcp-server.js" &\nwait\n' > "$T/agent.sh" ;;
    grandchild)  printf '( "$T_BIN/node" "$T_MCP" & wait ) &\nwait\n' > "$T/agent.sh" ;;
    none)        printf 'exec 3<>"$T_BLK"; read -r -u 3 x\n' > "$T/agent.sh" ;;
  esac
  env --default-signal=INT HERDR_PANE_ID=w1:p1 CEL_ROLE=reviewer \
      CEL_ROLE_FILE="$GC_WS/.cel/role-reviewer.md" CEL_WORKSPACE="$GC_WS" \
      T="$T" T_BIN="$T/bin" T_BLK="$T/blk" T_MCP="$HOME/.hindsight/coding-agents/dist/mcp-server.js" T_PREVIEW="$T/preview.js" \
      "$T/bin/claude" "$T/agent.sh" </dev/null &
  GC_PID=$!
  trap 'builtin kill -9 "$GC_PID" 2>/dev/null || true; pkill -9 -f "$T/" 2>/dev/null || true; rm -rf "$T"' EXIT
  local i
  for ((i=0;i<300;i++)); do
    [ "$(cat "/proc/$GC_PID/comm" 2>/dev/null)" = claude ] || { sleep 0.01; continue; }
    [ "$1" = none ] && break
    pgrep -f "$T/bin/(node|vite) " >/dev/null 2>&1 && break
    sleep 0.01
  done
  sleep 0.3
  # the foreground group herdr would report for the pane
  GC_FG="$GC_PID"
  case "$1" in
    grandchild) GC_FG="$GC_PID $(pgrep -f "$T/bin/node " | head -1)" ;;
    none) ;;
    *) GC_FG="$GC_PID $(pgrep -P "$GC_PID" | tr '\n' ' ')" ;;
  esac
  GC_AGENTS="$(jq -n --arg d "$PWD" '{result:{agents:[{pane_id:"w1:p1",name:"widget-task",agent:"claude",cwd:$d,agent_status:"idle",terminal_id:"term-1",state_change_seq:4,agent_session:{value:"session-1"}}]}}')"
  herdr() {
    case "$1 $2" in
      "pane process-info")
        jq -nc --arg fg "$GC_FG" --argjson shell "$$" --argjson pg "$GC_PID" \
          '{result:{process_info:{pane_id:"w1:p1",shell_pid:$shell,foreground_process_group_id:$pg,
            foreground_processes:[$fg | split(" ")[] | select(length > 0) | {pid: tonumber}]}}}';;
      *) return 1;;
    esac
  }
}

test_gc_identity_accepts_a_verified_runtime_with_its_declared_direct_child() {
  _gc_claude_fixture mcp
  local identity; identity="$(_gc_process_identity "$GC_PID" "$GC_AGENTS" demo)" \
    || { echo "verified Claude plus its direct Hindsight MCP child was refused"; return 1; }
  assert_contains "$identity" "\"pid\":\"$GC_PID\""
  assert_contains "$identity" "$GC_WS/.cel/role-reviewer.md"
  # the removable-agents gate reads the same foreground group
  _gc_agents_removable "$GC_AGENTS" "$PWD" demo \
    || { echo "removable gate refused the same pair"; return 1; }
}

test_gc_identity_still_accepts_a_runtime_that_has_no_helper() {
  _gc_claude_fixture none
  _gc_process_identity "$GC_PID" "$GC_AGENTS" demo >/dev/null
}

# A running preview/dev server or any tool child is NOT a declared helper: it
# stays an explicit veto - the widening is a name list, never "any child".
test_gc_identity_refuses_an_undeclared_child_such_as_a_preview() {
  _gc_claude_fixture other
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo || return 1
  assert_fails _gc_agents_removable "$GC_AGENTS" "$PWD" demo
}

# A declared helper that is not the root's DIRECT child (grandchild of the
# runtime through another process) is not owned evidence.
test_gc_identity_refuses_a_declared_helper_that_is_not_a_direct_child() {
  _gc_claude_fixture grandchild
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo
}

# A declared name with the wrong argv (same argv0, other script) is refused.
test_gc_identity_refuses_a_helper_with_the_right_name_and_the_wrong_script() {
  _gc_claude_fixture wrongscript
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo
}

# F4: the helper is the declared path under THIS user's home, not anything that
# ends with the same suffix. `node <elsewhere>/.hindsight/.../mcp-server.js` is
# another program with the same tail and is a veto.
test_gc_identity_refuses_a_look_alike_helper_outside_home() {
  _gc_claude_fixture elsewhere
  assert_fails _gc_process_identity "$GC_PID" "$GC_AGENTS" demo || return 1
  assert_fails _gc_agents_removable "$GC_AGENTS" "$PWD" demo
}

# the control: the same shape under $HOME passes (see the accepts-a-verified-
# runtime test above), so the veto above is about provenance and nothing else.
