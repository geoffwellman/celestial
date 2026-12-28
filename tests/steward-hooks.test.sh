# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# THE INBOX-HOOKS STEP (rust/crates/cel-steward/src/steps/hooks.rs), run as
# `cel steward --step inbox_hooks` against a fixture box. An orchestrator
# brought back without its inbox hook (a bare `omp --resume`, e.g. after a
# herdr restart) - or with the hook loaded but its `cel inbox watch --parent`
# child gone (deaf) - cannot receive mail. The steward restarts one that is
# safe to restart, and otherwise says so to root exactly once.
#
# The evidence is read natively from a fake /proc (CEL_PROC_ROOT): the agent
# process (pid 4242) with its argv, cwd, stat and children, and an optional
# watcher child (5151). herdr answers the roster and the pane read; the
# pane's pid, the restart and the runtime's hook declaration are stubbed
# through the bridge's suite seam (CEL_BRIDGE_TEST_STUBS). The hook argv names
# both trees' hook file (the old bash tree's CEL_ROOT differs from ours), so
# the parity cases read the same evidence on either side.
_HOOK_FRAME_EMPTY=$'● done\n────────────\n\n────────────\n~/alpha  ctx 12%'
_HOOK_FRAME_DRAFT=$'● done\n────────────\nhalf a thought\n────────────\nfooter'

_hooks_box() {
  sp_setup || return 1
  export SP_FX CEL_PROC_ROOT="$SP_FX/proc"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  mkdir -p "$SP_FX/alpha/products/bundle" "$SP_FX/alpha/repos/widget" \
    "$SP_FX/alpha/.cel/solo/bundle/lane-disk-cleanup" "$CEL_PROC_ROOT"
  cat > "$SP_FX/alpha/workspace.yaml" <<'YAML'
name: alpha
runtime: {orchestrator: omp}
products:
  - {name: bundle, repos: [widget]}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git"}
YAML
  printf '100000.25 1.00\n' > "$CEL_PROC_ROOT/uptime"
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "agent list") [ ! -e "$SP_FX/herdr-down" ] || exit 1
    if [ -f "$SP_ROSTER" ]; then cat "$SP_ROSTER"; else echo '{"result":{"agents":[]}}'; fi ;;
  "pane read") f="$SP_FX/pane.\$(printf '%s' "\$3" | tr ':/' '__')"; [ -f "\$f" ] || exit 1; cat "\$f" ;;
  "workspace list") echo '{"result":{"workspaces":[]}}' ;;
  *) echo '{}' ;;
esac
SH
  chmod +x "$T/bin/herdr"
  cat > "$SP_STUBS" <<EOF
_run_pane_pid() { local f="$SP_FX/pid.\$(printf '%s' "\$1" | tr ':/' '__')"; _RUN_PID=""; [ -f "\$f" ] || return 1; _RUN_PID="\$(cat "\$f")"; }
_steward_restart_orch() { printf '%s\n' "\$*" >> "$SP_FX/steward/restarted"; [ ! -e "$SP_FX/restart-fails" ]; }
agent_inbox_hook() {
  case "\$1:\$2" in
    omp:flag|pi:flag) printf -- '--extension' ;;
    omp:file) printf 'hooks/inbox.omp.ts' ;;
    pi:file) printf 'hooks/inbox.pi.ts' ;;
  esac
}
EOF
  # bundle-orch, idle in w:p2 with an empty composer, launched without its hook
  _roster "bundle-orch|w:p2|idle|omp|$SP_FX/alpha/products/bundle"
  _pane w:p2 4242 "$_HOOK_FRAME_EMPTY"
  _agent omp --resume=/s/1.jsonl
}

_roster() { # name|pane|status|runtime|cwd ...
  local e n p s a c out=""
  for e in "$@"; do
    IFS='|' read -r n p s a c <<< "$e"
    out="$out${out:+,}$(jq -cn --arg n "$n" --arg p "$p" --arg s "$s" --arg a "$a" --arg c "$c" \
      '{name: $n, pane_id: $p, agent_status: $s, agent: $a, cwd: $c}')"
  done
  printf '{"result":{"agents":[%s]}}\n' "$out" > "$SP_ROSTER"
}
_pane() { # <pane> <pid> [screen]: the pane's process, and what it shows
  local f; f="$(printf '%s' "$1" | tr ':/' '__')"
  printf '%s' "$2" > "$SP_FX/pid.$f"
  if [ $# -ge 3 ]; then printf '%s' "$3" > "$SP_FX/pane.$f"; else rm -f "$SP_FX/pane.$f"; fi
}

_proc() { # <pid> <ppid> <start ticks> <cwd> <argv...>
  local pid="$1" ppid="$2" start="$3" cwd="$4" d z; shift 4
  d="$CEL_PROC_ROOT/$pid"; rm -rf "$d"; mkdir -p "$d/task/$pid"
  z="$(printf '0 %.0s' {1..17})"
  printf '%s (%s) S %s %s%s 0 0\n' "$pid" "${1##*/}" "$ppid" "$z" "$start" > "$d/stat"
  printf 'Name:\t%s\nUmask:\t0002\nPPid:\t%s\n' "${1##*/}" "$ppid" > "$d/status"
  printf '%s\0' "$@" > "$d/cmdline"
  ln -s "$cwd" "$d/cwd"
  : > "$d/task/$pid/children"
}
# The agent, up for a day: argv as given.
_agent() { _proc 4242 1 100 "${AGENT_CWD:-$SP_FX/alpha/products/bundle}" "$@"; }
_hooked() { _agent omp --resume=/s/1.jsonl --extension "$T/old/hooks/inbox.omp.ts" --extension "$CEL_ROOT/hooks/inbox.omp.ts"; }
# Its `cel inbox watch --parent 4242` child, in the Rust shape (or bash).
_watcher() { # [rust|bash] [extra argv...]
  local shape="${1:-rust}"; shift || true
  if [ "$shape" = bash ]; then
    _proc 5151 4242 300 "${AGENT_CWD:-$SP_FX/alpha/products/bundle}" /bin/bash "$CEL_ROOT/bin/cel" inbox watch --parent 4242 "$@"
  else
    _proc 5151 4242 300 "${AGENT_CWD:-$SP_FX/alpha/products/bundle}" "$XDG_DATA_HOME/cel/bin/current/cel" inbox watch --workspace alpha --parent 4242 "$@"
  fi
  printf '5151 ' > "$CEL_PROC_ROOT/4242/task/4242/children"
}
_no_watcher() { rm -rf "$CEL_PROC_ROOT/5151"; : > "$CEL_PROC_ROOT/4242/task/4242/children"; }

_hooks() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step inbox_hooks; }
_restarted() { cat "$SP_FX/steward/restarted" 2>/dev/null || true; }
_root_mail() { cmd_inbox read --for root --workspace alpha --all 2>/dev/null; }
_root_open() { cmd_inbox open --for root --workspace alpha --json 2>/dev/null | jq -s 'length'; }
_seen_old() { sed -i "s/^\\($1\\) .*/\\1 1/" "$CEL_STEWARD_STATE"; }   # a sighting long ago
_fresh() { rm -f "$CEL_STEWARD_STATE" "$SP_FX/steward/restarted" "$SP_FX/restart-fails"; rm -rf "${CEL_INBOX_DIR:?}"/*; }

# An agent in a sandbox (docs/sandboxes.md "Agents"): its Rex window runs
# `cel sandbox attach`, so no host runtime carries the hook - and host hooks
# never go into a sandbox. Its Rex receipt names the sandbox, and that
# sandbox's live receipt names the agent.
# A live Rex receipt of another agent in <pane> (a real process of this test, so its start is the kernel's): the
# pane's process is found, and no receipt of this agent is owned by it.
_other_rex_receipt() { # <pane> <cwd> [runtime, omp by default]
  local pid st
  sleep 120 & pid=$!
  st="$(awk '{ print $22 }' "/proc/$pid/stat")"
  export CEL_REX_STATE="$SP_FX/rex"
  mkdir -p "$CEL_REX_STATE"
  jq -n --argjson pid "$pid" --arg st "$st" --arg cwd "$2" --arg p "$1" --arg rt "${3:-omp}" \
    '{name: "other-orch", agent: $rt, agent_status: "idle", backend: "rex", pid: $pid, pid_start: $st, cwd: $cwd,
      workspace: "alpha", role: "orchestrator", rex_session: ($p / "/")[1], rex_block: ($p / "/")[2], pane_id: $p,
      relaunch: ["run", "orchestrator", "--product", "other"]}' > "$CEL_REX_STATE/other-orch.json"
  chmod 600 "$CEL_REX_STATE/other-orch.json"
}
_sandbox_agent() { # <state: running|stopped|destroyed> [rex receipt's sandbox]
  local id=sbx-1-abc state="$1" named="${2:-sbx-1-abc}"
  export CEL_REX_STATE="$SP_FX/rex"
  mkdir -p "$CEL_REX_STATE" "$XDG_DATA_HOME/cel/sandbox/receipts"
  _roster "bundle-orch|rex/session:1/block:1|idle|pi|$SP_FX/alpha/products/bundle"
  _pane rex/session:1/block:1 4242 "$_HOOK_FRAME_EMPTY"
  _agent "$XDG_DATA_HOME/cel/bin/current/cel" sandbox attach "$id"
  # A valid receipt, its process not proven live here: the roster stays the
  # fixture's. Its relaunch line is the one the fix names: launched with a
  # profile on the default caps, which were raised by hand on the sandbox since.
  jq -n --arg s "$named" '{name: "bundle-orch", agent: "pi", backend: "rex", pane_id: "rex/session:1/block:1",
      pid: 999999, pid_start: "0", sandbox: $s,
      relaunch: ["run", "orchestrator", "--product", "bundle", "--workspace", "alpha", "--profile", "pi-x", "--sandbox", "daytona", "--sandbox-models", "m1",
        "--sandbox-max-tokens", "2000000", "--sandbox-max-requests", "1000", "--sandbox-ttl", "1440"]}' \
    > "$CEL_REX_STATE/bundle-orch.json"
  jq -n --arg id "$id" --arg st "$state" '{schema: 1, id: $id, owner: "bundle-orch", workspace: "alpha", provider: "daytona",
      purpose: "agent", agent: "bundle-orch", state: $st, caps: {models: ["m1"], max_tokens: 100000000, max_requests: 100000}}' > "$XDG_DATA_HOME/cel/sandbox/receipts/$id.json"
}
_sandbox_relayed() { # <seconds ago the relay passed> [wake state] [seconds ago it was seen]
  local f="$XDG_DATA_HOME/cel/sandbox/receipts/sbx-1-abc.json" now; now="$(date +%s)"
  jq --argjson r "$((now - $1))" --arg w "${2:-}" --argjson s "$((now - ${3:-0}))" \
    '.relayed_at = $r | if $w == "" then del(.wake) else .wake = {state: $w, ts: 1, seen_at: $s} end' "$f" > "$SP_FX/r" && mv "$SP_FX/r" "$f"
}
_wake_open() { cmd_inbox open --for root --workspace alpha --json 2>/dev/null | jq -s '[.[] | select(.fp == "orch-sandbox-wake-bundle")] | length'; }

test_inbox_hooks_an_agent_in_a_sandbox_whose_wake_reports_is_left_alone() {
  _hooks_box || { sp_teardown; return 1; }
  _sandbox_agent running
  _sandbox_relayed 5 watching 30
  # An alert from before the steward knew it is withdrawn.
  cmd_inbox send root "steward: bundle-orch cannot receive mail" --kind blocked --workspace alpha \
    --from steward --fp orch-nohook-bundle >/dev/null 2>&1
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
  assert_eq "$(_root_open)" "0" || { echo "open:"; cmd_inbox open --for root --workspace alpha --json; sp_teardown; return 1; }
  ! _root_mail | grep -q -- '--restart' || { echo "a restart was suggested"; _root_mail; sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_an_agent_in_a_sandbox_without_its_wake_is_told_once_with_the_sandbox_fix() {
  _hooks_box || { sp_teardown; return 1; }
  _sandbox_agent running
  _sandbox_relayed 5
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { echo "the steward restarted it"; sp_teardown; return 1; }
  assert_eq "$(_wake_open)" 1 || { _root_mail; sp_teardown; return 1; }
  assert_eq "$(_root_mail | grep -c 'in-sandbox inbox wake is not running' || true)" 1 || { _root_mail; sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "runs in sandbox sbx-1-abc and its in-sandbox inbox wake is not running (no in-sandbox inbox wake has reported)" || { sp_teardown; return 1; }
  # The fix restarts only the runtime, in the same sandbox, and says so: it
  # never tells the owner to do anything that loses the sandbox. It keeps the
  # profile the agent was launched on, and names no caps: the reused
  # sandbox keeps its own (never the launch's old defaults).
  assert_contains "$(_root_mail)" "To start only its runtime again, in the same sandbox: close its Rex window (that only detaches from the sandbox, which keeps running with its files), then run this, which ends and starts again only the runtime's tmux session there and never stops, recreates or destroys the sandbox: cel agent start orchestrator --product bundle --workspace alpha --profile pi-x --sandbox daytona --sandbox-models m1 --restart" || { _root_mail; sp_teardown; return 1; }
  ! _root_mail | grep -Eq -- '--sandbox-max-|2000000' || { echo "the fix names the launch's caps"; _root_mail; sp_teardown; return 1; }
  # A wake that went deaf, or stopped reporting, is the same.
  _fresh; _sandbox_relayed 5 deaf 30
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_contains "$(_root_mail)" "its inbox wake says deaf" || { _root_mail; sp_teardown; return 1; }
  _fresh; _sandbox_relayed 5 watching 1200
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_contains "$(_root_mail)" "its inbox wake has not reported for 20 minutes" || { _root_mail; sp_teardown; return 1; }
  # Back: the alert is withdrawn.
  _sandbox_relayed 5 watching 10
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_wake_open)" 0 || { _root_mail; sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_a_sandbox_agent_is_not_judged_without_a_current_relay_or_while_stopped() {
  _hooks_box || { sp_teardown; return 1; }
  _sandbox_agent running
  _sandbox_relayed 900
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 0 || { _root_mail; sp_teardown; return 1; }
  _fresh; _sandbox_agent stopped; _sandbox_relayed 5
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 0 || { _root_mail; sp_teardown; return 1; }
  # A missing wake is said only once it has stayed missing (120 s by default).
  _fresh; _sandbox_agent running; _sandbox_relayed 5
  _hooks >/dev/null 2>&1
  assert_eq "$(_wake_open)" 0 || { _root_mail; sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_a_sandbox_that_is_gone_or_not_its_own_proves_nothing() {
  local said
  _hooks_box || { sp_teardown; return 1; }
  # Destroyed: no longer the agent's sandbox, so the usual rules apply. Its pane's process is found through another agent's live
  # receipt, which proves nothing about this one: the rules then say that its evidence is unverified.
  _sandbox_agent destroyed; _other_rex_receipt rex/session:1/block:1 "$SP_FX/alpha/products/bundle" pi
  said="$(_hooks 2>&1)"
  ! _root_mail | grep -q 'runs in sandbox' || { echo "a destroyed sandbox exempted it"; sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "bundle-orch native inbox evidence is unverified" || { echo "a destroyed sandbox silenced the usual rules: $said"; sp_teardown; return 1; }
  _fresh
  # A live sandbox whose receipt names another agent proves nothing either.
  _sandbox_agent running; _other_rex_receipt rex/session:1/block:1 "$SP_FX/alpha/products/bundle" pi
  jq '.agent = "someone-else"' "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-1-abc.json" > "$SP_FX/r" \
    && mv "$SP_FX/r" "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-1-abc.json"
  said="$(_hooks 2>&1)"
  ! _root_mail | grep -q 'runs in sandbox' || { echo "another agent's sandbox exempted it"; sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "bundle-orch native inbox evidence is unverified" || { echo "another agent's sandbox silenced the usual rules: $said"; sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_restarts_a_stripped_idle_orchestrator_once_and_tells_root() {
  _hooks_box || { sp_teardown; return 1; }
  local out; out="$(_hooks 2>/dev/null)"
  assert_eq "$(_restarted)" "bundle alpha" || { sp_teardown; return 1; }
  assert_contains "$out" "bundle-orch" || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "bundle-orch came back without its inbox hook (probably a herdr restart); restarted it with the full launch line" || { sp_teardown; return 1; }
  sp_teardown
}

# A turn that ended on an error has ended: before, omp called that idle, and the restart must not be lost with the word.
test_inbox_hooks_restarts_a_stripped_orchestrator_whose_turn_ended_on_an_error() {
  _hooks_box || { sp_teardown; return 1; }
  _roster "bundle-orch|w:p2|error|omp|$SP_FX/alpha/products/bundle"
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "bundle alpha" || { _root_mail; sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_does_not_restart_a_working_stripped_orchestrator_and_says_so_once() {
  _hooks_box || { sp_teardown; return 1; }
  _roster "bundle-orch|w:p2|working|omp|$SP_FX/alpha/products/bundle"
  _hooks >/dev/null 2>&1
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
  assert_eq "$(_root_open)" "1" || { sp_teardown; return 1; }
  assert_eq "$(_root_mail | grep -c 'cannot receive mail' || true)" "1" || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "cel agent start orchestrator --product bundle --workspace alpha --restart" || { sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_does_not_restart_over_a_draft() {
  _hooks_box || { sp_teardown; return 1; }
  _pane w:p2 4242 "$_HOOK_FRAME_DRAFT"
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "cannot receive mail" || { sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_escalates_when_the_restart_comes_back_stripped() {
  _hooks_box || { sp_teardown; return 1; }
  _hooks >/dev/null 2>&1
  _hooks >/dev/null 2>&1   # still stripped on the next tick
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted | wc -l)" "1" || { sp_teardown; return 1; }
  assert_eq "$(_root_mail | grep -c 'still without its inbox hook' || true)" "1" || { sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_leaves_an_orchestrator_with_its_hook_alone() {
  _hooks_box || { sp_teardown; return 1; }
  _hooked; _watcher
  local out; out="$(_hooks 2>/dev/null)"
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
  assert_eq "$out" "" || { sp_teardown; return 1; }
  assert_eq "$(_root_mail)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# b292: an agent whose roster gives no runtime is said to root once it has lasted the deaf-confirm time from its
# first sight (a pass alone says nothing). Further passes add no mail, nothing is checked or restarted, and the
# item clears when the runtime shows.
test_inbox_hooks_says_an_unknown_runtime_once_it_lasts_and_adds_no_mail_on_a_further_pass() {
  _hooks_box || { sp_teardown; return 1; }
  _roster "bundle-orch|w:p2|idle||$SP_FX/alpha/products/bundle"
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 0 || { sp_teardown; return 1; }
  _seen_old orch-runtime-unknown-seen-alpha-bundle
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 1 || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "runtime is not known" || { sp_teardown; return 1; }
  local before after
  before="$(wc -l < "$CEL_INBOX_DIR/alpha.jsonl")"
  _hooks >/dev/null 2>&1
  after="$(wc -l < "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_eq "$after" "$before" || { sp_teardown; return 1; }
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
  _roster "bundle-orch|w:p2|idle|omp|$SP_FX/alpha/products/bundle"
  _hooked; _watcher
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# b292: an agent that goes is taken back: its item clears and its sight is forgotten, so an agent that returns
# unknown waits its confirm time again. A roster that could not be read takes nothing back.
test_inbox_hooks_takes_an_unknown_runtime_back_when_the_agent_goes_and_waits_again_when_it_returns() {
  _hooks_box || { sp_teardown; return 1; }
  _roster "bundle-orch|w:p2|idle||$SP_FX/alpha/products/bundle"
  _hooks >/dev/null 2>&1
  _seen_old orch-runtime-unknown-seen-alpha-bundle
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 1 || { sp_teardown; return 1; }
  _roster
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 0 || { sp_teardown; return 1; }
  assert_eq "$(grep -c '^orch-runtime-unknown-seen-alpha-bundle ' "$CEL_STEWARD_STATE" || true)" 0 || { sp_teardown; return 1; }
  _roster "bundle-orch|w:p2|idle||$SP_FX/alpha/products/bundle"
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 0 || { sp_teardown; return 1; }
  _seen_old orch-runtime-unknown-seen-alpha-bundle
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 1 || { sp_teardown; return 1; }
  touch "$SP_FX/herdr-down"
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 1 || { sp_teardown; return 1; }
  assert_eq "$(grep -c '^orch-runtime-unknown-seen-alpha-bundle ' "$CEL_STEWARD_STATE" || true)" 1 || { sp_teardown; return 1; }
  rm -f "$SP_FX/herdr-down"
  sp_teardown
}

# b292: the first sight is kept per workspace: a second workspace with a product of the same name keeps its own.
test_inbox_hooks_keeps_the_first_sight_of_an_unknown_runtime_apart_per_workspace() {
  _hooks_box || { sp_teardown; return 1; }
  mkdir -p "$SP_FX/beta/products/bundle"
  printf 'name: beta\nproducts:\n  - {name: bundle, repos: []}\n' > "$SP_FX/beta/workspace.yaml"
  printf '  beta: {path: "%s/beta"}\n' "$SP_FX" >> "$CEL_REGISTRY"
  _roster "bundle-orch|w:p2|idle||$SP_FX/alpha/products/bundle"
  _hooks >/dev/null 2>&1
  _seen_old orch-runtime-unknown-seen-alpha-bundle
  _hooks >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -s length)" 1 || { sp_teardown; return 1; }
  assert_eq "$(cmd_inbox open --for root --workspace beta --json | jq -s length)" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# A cwd that is not the agent's (here: its process stands elsewhere) is no
# evidence either way: an earlier missing-hook claim is withdrawn, nothing is
# restarted, and root is told the evidence is unverified - once.
test_inbox_hooks_unknown_evidence_replaces_unproven_failure_without_restart() {
  _hooks_box || { sp_teardown; return 1; }
  cmd_inbox send root 'previous missing-hook claim' --from steward --workspace alpha --kind blocked --fp orch-nohook-bundle >/dev/null
  AGENT_CWD="$SP_FX/alpha/repos/widget" _agent omp --resume=/s/1.jsonl
  _hooks >/dev/null 2>&1
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" '' || { sp_teardown; return 1; }
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -sc '[.[].fp]')" '["orch-hook-unverified-bundle"]' || { sp_teardown; return 1; }
  _hooked; _watcher
  _hooks >/dev/null 2>&1
  assert_eq "$(_root_open)" 0 || { sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_observable_missing_hook_after_unknown_remains_actionable() {
  _hooks_box || { sp_teardown; return 1; }
  AGENT_CWD="$SP_FX/alpha/repos/widget" _agent omp --resume=/s/1.jsonl
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" '' || { sp_teardown; return 1; }
  _agent omp --resume=/s/1.jsonl
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" 'bundle alpha' || { sp_teardown; return 1; }
  assert_eq "$(_root_open)" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# DEAF: the hook is in argv but its `cel inbox watch --parent` child is gone.
# Same rule as stripped - restart only an idle agent with an empty composer -
# once the deafness has outlasted the hook's own restart backoff.
test_inbox_hooks_restarts_a_deaf_idle_orchestrator_once_it_stays_deaf() {
  _hooks_box || { sp_teardown; return 1; }
  _hooked
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }   # first sighting: could be the hook's own restart gap
  assert_eq "$(_root_mail)" "" || { sp_teardown; return 1; }
  # the next tick, past the confirmation window
  _seen_old orch-deaf-seen-alpha-bundle
  local out; out="$(_hooks 2>/dev/null)"
  assert_eq "$(_restarted)" "bundle alpha" || { sp_teardown; return 1; }
  assert_contains "$out" "bundle-orch has its inbox hook but no live inbox watcher - restarted it" || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "bundle-orch has its inbox hook but no live inbox watcher (its cel inbox watch --parent child is gone); restarted it so its inbox hook starts a new watcher" || { sp_teardown; return 1; }
  ! grep -q '^orch-deaf-seen-' "$CEL_STEWARD_STATE" || { echo "restarted agent's sighting kept"; sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_forgets_deafness_that_heals_before_it_is_confirmed() {
  _hooks_box || { sp_teardown; return 1; }
  _hooked
  _hooks >/dev/null 2>&1
  grep -q '^orch-deaf-seen-alpha-bundle ' "$CEL_STEWARD_STATE" || { echo "deafness not recorded"; sp_teardown; return 1; }
  _watcher
  _hooks >/dev/null 2>&1
  ! grep -q '^orch-deaf-seen-' "$CEL_STEWARD_STATE" || { echo "healed deafness still recorded"; sp_teardown; return 1; }
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# A row that vanishes (agent gone, roster unreadable) ends the sighting: an
# agent that comes back deaf later is confirmed afresh, not on an old stamp.
test_inbox_hooks_forgets_deafness_whose_row_vanished() {
  _hooks_box || { sp_teardown; return 1; }
  _hooked
  _hooks >/dev/null 2>&1
  _seen_old orch-deaf-seen-alpha-bundle
  _roster
  _hooks >/dev/null 2>&1
  ! grep -q '^orch-deaf-seen-' "$CEL_STEWARD_STATE" || { echo "vanished row's sighting kept"; sp_teardown; return 1; }
  _roster "bundle-orch|w:p2|idle|omp|$SP_FX/alpha/products/bundle"
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
  # and so does a roster that cannot be read at all
  _seen_old orch-deaf-seen-alpha-bundle
  : > "$SP_FX/herdr-down"
  _hooks >/dev/null 2>&1
  ! grep -q '^orch-deaf-seen-' "$CEL_STEWARD_STATE" || { echo "unreadable roster's sighting kept"; sp_teardown; return 1; }
  sp_teardown
}

test_inbox_hooks_does_not_restart_a_deaf_orchestrator_over_a_draft() {
  _hooks_box || { sp_teardown; return 1; }
  _hooked; _pane w:p2 4242 "$_HOOK_FRAME_DRAFT"
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "cannot receive mail - its inbox hook is loaded but its inbox watcher is gone" || { sp_teardown; return 1; }
  sp_teardown
}

_lane_box() {
  _hooks_box || return 1
  _roster "bundle-disk-cleanup|w:p3|idle|omp|$SP_FX/alpha/.cel/solo/bundle/lane-disk-cleanup"
  _pane w:p3 4242 "$_HOOK_FRAME_EMPTY"
  AGENT_CWD="$SP_FX/alpha/.cel/solo/bundle/lane-disk-cleanup" _hooked
}

test_inbox_hooks_restarts_a_deaf_solo_lane_as_a_lane() {
  _lane_box || { sp_teardown; return 1; }
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "bundle alpha disk-cleanup" || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" "bundle-disk-cleanup has its inbox hook but no live inbox watcher" || { sp_teardown; return 1; }
  sp_teardown
}

# With no confirmation delay a lane is restarted on its very first sighting:
# the sighting is recorded before the decision's clock is read, so its age is
# never negative, whichever second each read lands in.
test_inbox_hooks_zero_confirm_deaf_lane_restarts_on_its_first_sighting() {
  _lane_box || { sp_teardown; return 1; }
  [ ! -e "$CEL_STEWARD_STATE" ] || ! grep -q '^orch-deaf-seen-' "$CEL_STEWARD_STATE" || { sp_teardown; return 1; }
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" 'bundle alpha disk-cleanup' || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" 'bundle-disk-cleanup has its inbox hook but no live inbox watcher' || { sp_teardown; return 1; }
  sp_teardown
}

# The composer is empty only when the pane PROVES it: an editor box between
# two dividers with nothing in it. Anything else - text, no box, an empty
# read, no read - is a draft the steward must not kill.
test_inbox_hooks_composer_is_empty_only_when_provably_so() {
  _hooks_box || { sp_teardown; return 1; }
  local screen out
  for screen in "$_HOOK_FRAME_DRAFT" $'● done\nno editor box here' "" none; do
    _fresh
    if [ "$screen" = none ]; then _pane w:p2 4242; else _pane w:p2 4242 "$screen"; fi
    out="$(_hooks 2>/dev/null)"
    assert_eq "$(_restarted)" "" || { sp_teardown; return 1; }
    assert_contains "$out" "bundle-orch has no inbox hook and its composer may hold a draft - not restarting it" || { sp_teardown; return 1; }
  done
  _fresh
  _pane w:p2 4242 $'● done\n  ━━━━━━━━  \n  ❯ \n\n══════════\nfooter'
  _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "bundle alpha" || { sp_teardown; return 1; }
  sp_teardown
}

# The hook's watcher is recognised in both shapes, and only exactly: a bare Pi
# (its argv rewritten by its title) hears mail only through an exact
# `cel inbox watch --parent <pid>` child in its own cwd; a hooked agent is
# deaf only when no child of any thread has those words, and only once it
# has been up past the grace.
test_inbox_hooks_reads_both_watcher_shapes() {
  _hooks_box || { sp_teardown; return 1; }
  _roster "bundle-orch|w:p2|idle|pi|$SP_FX/alpha/products/bundle"
  local shape extra out
  for shape in rust bash; do
    _fresh; _agent pi "" "" ""; _watcher "$shape"
    out="$(_hooks 2>/dev/null)"
    assert_eq "$out" "" || { echo "bare pi with a $shape watcher"; sp_teardown; return 1; }
  done
  # not exact: a stray argument, a second --parent, another parent pid
  for extra in --stray "--parent 4242" ; do
    _fresh; _agent pi "" "" ""
    # shellcheck disable=SC2086
    _watcher rust $extra
    out="$(_hooks 2>/dev/null)"
    assert_contains "$out" "bundle-orch inbox evidence is unknown" || { echo "inexact watcher: $extra"; sp_teardown; return 1; }
  done
  _fresh; _agent pi "" "" ""; _watcher rust; printf 'Name:\tcel\nPPid:\t1\n' > "$CEL_PROC_ROOT/5151/status"
  assert_contains "$(_hooks 2>/dev/null)" "bundle-orch inbox evidence is unknown" || { sp_teardown; return 1; }
  # a hooked omp: any child with the words is enough, whatever its shape
  _roster "bundle-orch|w:p2|idle|omp|$SP_FX/alpha/products/bundle"
  _fresh; _hooked; _watcher rust --stray
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { echo "inexact watcher read deaf"; sp_teardown; return 1; }
  # ...and a young process is not deaf yet; past the grace it is
  _fresh; _hooked; _proc 4242 1 $(( (100000 - 60) * $(getconf CLK_TCK) )) "$SP_FX/alpha/products/bundle" \
    omp --resume=/s/1.jsonl --extension "$T/old/hooks/inbox.omp.ts" --extension "$CEL_ROOT/hooks/inbox.omp.ts"
  CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "" || { echo "young process read deaf"; sp_teardown; return 1; }
  CEL_INBOX_DEAF_GRACE=30 CEL_STEWARD_DEAF_CONFIRM=0 _hooks >/dev/null 2>&1
  assert_eq "$(_restarted)" "bundle alpha" || { echo "past a shorter grace, not deaf"; sp_teardown; return 1; }
  sp_teardown
}

# The same box through the bash `_steward_inbox_hooks` (with its bash
# run_stripped_orchestrators) and the native step: what each said, mailed,
# restarted and recorded is the same, case by case.
test_inbox_hooks_rust_matches_the_bash() {
  _hooks_box || { sp_teardown; return 1; }
  local now
  # stripped, idle, empty composer: restarted, root told
  sp_save; sp_case restarted inbox_hooks
  # the next tick, still stripped: escalated; and the one after, left alone
  sp_save; sp_case escalated inbox_hooks
  sp_save; sp_case left_escalated inbox_hooks
  # a claim from 10m30s ago is the same escalation, with its age
  _fresh; now="$(date +%s)"; printf 'orch-hook-restart-alpha-bundle %s\n' "$((now - 630))" > "$CEL_STEWARD_STATE"
  sp_save; sp_case claimed inbox_hooks
  # the restart fails: raised as stuck
  _fresh; : > "$SP_FX/restart-fails"
  sp_save; sp_case restart_failed inbox_hooks
  # working: said once, then not again
  _fresh; _roster "bundle-orch|w:p2|working|omp|$SP_FX/alpha/products/bundle"
  sp_save; sp_case working inbox_hooks
  sp_save; sp_case working_again inbox_hooks
  _roster "bundle-orch|w:p2|idle|omp|$SP_FX/alpha/products/bundle"
  # a draft, and a pane that cannot be read
  _fresh; _pane w:p2 4242 "$_HOOK_FRAME_DRAFT"
  sp_save; sp_case draft inbox_hooks
  _fresh; _pane w:p2 4242
  sp_save; sp_case no_read inbox_hooks
  _pane w:p2 4242 "$_HOOK_FRAME_EMPTY"
  # unknown: a Rex pane whose live receipt is another agent's, so it is no owned receipt, over an earlier claim
  _fresh; _roster "bundle-orch|rex/s1/b1|idle|omp|$SP_FX/alpha/products/bundle"; _pane rex/s1/b1 4242 "$_HOOK_FRAME_EMPTY"
  _other_rex_receipt rex/s1/b1 "$SP_FX/alpha/products/bundle"
  cmd_inbox send root 'previous missing-hook claim' --from steward --workspace alpha --kind blocked --fp orch-nohook-bundle >/dev/null
  sp_save; sp_case unknown inbox_hooks
  _roster "bundle-orch|w:p2|idle|omp|$SP_FX/alpha/products/bundle"
  # ok: the hook and its watcher, over that unverified claim
  _hooked; _watcher
  sp_save; sp_case ok inbox_hooks
  # deaf: first seen (recorded only), then confirmed (restarted)
  _fresh; _no_watcher
  sp_save; sp_case deaf_first inbox_hooks
  _seen_old orch-deaf-seen-alpha-bundle
  sp_save; sp_case deaf_confirmed inbox_hooks
  # deaf over a draft; a deaf lane; a young process (not deaf)
  _fresh; _pane w:p2 4242 "$_HOOK_FRAME_DRAFT"
  sp_save; CEL_STEWARD_DEAF_CONFIRM=0 sp_case deaf_draft inbox_hooks
  _pane w:p2 4242 "$_HOOK_FRAME_EMPTY"
  _fresh; _roster "bundle-disk-cleanup|w:p3|idle|omp|$SP_FX/alpha/.cel/solo/bundle/lane-disk-cleanup"; _pane w:p3 4242 "$_HOOK_FRAME_EMPTY"
  AGENT_CWD="$SP_FX/alpha/.cel/solo/bundle/lane-disk-cleanup" _hooked
  sp_save; CEL_STEWARD_DEAF_CONFIRM=0 sp_case deaf_lane inbox_hooks
  _fresh; _roster "bundle-orch|w:p2|idle|omp|$SP_FX/alpha/products/bundle"
  _proc 4242 1 $(( (100000 - 60) * $(getconf CLK_TCK) )) "$SP_FX/alpha/products/bundle" \
    omp --resume=/s/1.jsonl --extension "$T/old/hooks/inbox.omp.ts" --extension "$CEL_ROOT/hooks/inbox.omp.ts"
  sp_save; CEL_STEWARD_DEAF_CONFIRM=0 sp_case young inbox_hooks
  # a sighting whose row vanished, and one whose roster cannot be read
  _fresh; printf 'orch-deaf-seen-alpha-bundle 1\n' > "$CEL_STEWARD_STATE"; _roster
  sp_save; sp_case vanished inbox_hooks
  printf 'orch-deaf-seen-alpha-bundle 1\n' > "$CEL_STEWARD_STATE"; : > "$SP_FX/herdr-down"
  sp_save; sp_case no_roster inbox_hooks
  rm -f "$SP_FX/herdr-down"
  # a bare Pi: its exact watcher is its hook; without one, unknown
  _fresh; _roster "bundle-orch|w:p2|idle|pi|$SP_FX/alpha/products/bundle"; _agent pi "" "" ""; _watcher
  sp_save; sp_case bare_pi inbox_hooks
  _no_watcher
  sp_save; sp_case bare_pi_unknown inbox_hooks
  # claude takes no extension hook: no row at all
  _fresh; _roster "bundle-orch|w:p2|idle|claude|$SP_FX/alpha/products/bundle"; _agent claude --resume x
  sp_save; sp_case claude inbox_hooks
  local c
  for c in restarted escalated left_escalated claimed restart_failed working working_again draft no_read \
    unknown ok deaf_first deaf_confirmed deaf_draft deaf_lane young vanished no_roster bare_pi bare_pi_unknown claude; do
    sp_same "$c" || { sp_teardown; return 1; }
  done
  assert_contains "$(sp_got restarted out)" "bundle-orch came back without its inbox hook - restarted it" || { sp_teardown; return 1; }
  assert_contains "$(sp_got restarted state)" "bundle alpha" || { sp_teardown; return 1; }
  assert_contains "$(sp_got escalated mail)" "was restarted 0m ago and came back still without its inbox hook" || { sp_teardown; return 1; }
  [ "$(grep -c 'orch-nohook-stuck-bundle' "$T/new.r/left_escalated/mail")" = "$(grep -c 'orch-nohook-stuck-bundle' "$T/new.r/escalated/mail")" ] \
    || { echo "escalated again"; sp_teardown; return 1; }
  assert_contains "$(sp_got claimed mail)" "was restarted 10m ago" || { sp_teardown; return 1; }
  assert_contains "$(sp_got restart_failed out)" "bundle-orch has no inbox hook and the restart failed" || { sp_teardown; return 1; }
  assert_contains "$(sp_got working out)" "and it is working - not restarting it" || { sp_teardown; return 1; }
  assert_eq "$(grep -c 'cannot receive mail' "$T/new.r/working_again/mail")" "1" || { sp_teardown; return 1; }
  assert_contains "$(sp_got draft mail)" "and its composer may hold a draft, so the steward will not restart it" || { sp_teardown; return 1; }
  assert_contains "$(sp_got no_read out)" "its composer may hold a draft" || { sp_teardown; return 1; }
  assert_contains "$(sp_got unknown mail)" "cleared: bundle-orch missing-hook claim is unproven" || { sp_teardown; return 1; }
  assert_contains "$(sp_got unknown mail)" '"fp":"orch-hook-unverified-bundle"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got ok mail)" "cleared: bundle-orch inbox evidence is observable again" || { sp_teardown; return 1; }
  assert_contains "$(sp_got deaf_first state)" "orch-deaf-seen-alpha-bundle <clock>" || { sp_teardown; return 1; }
  assert_eq "$(sp_got deaf_first out)" "" || { sp_teardown; return 1; }
  assert_contains "$(sp_got deaf_confirmed out)" "has its inbox hook but no live inbox watcher - restarted it" || { sp_teardown; return 1; }
  assert_contains "$(sp_got deaf_draft mail)" "its inbox hook is loaded but its inbox watcher is gone" || { sp_teardown; return 1; }
  assert_contains "$(sp_got deaf_lane state)" "bundle alpha disk-cleanup" || { sp_teardown; return 1; }
  assert_eq "$(sp_got young out)" "" || { sp_teardown; return 1; }
  if grep -q 'orch-deaf-seen-' "$T/new.r/vanished/state" "$T/new.r/no_roster/state"; then echo "a vanished sighting kept"; sp_teardown; return 1; fi
  assert_eq "$(sp_got bare_pi out)" "" || { sp_teardown; return 1; }
  assert_contains "$(sp_got bare_pi_unknown out)" "inbox evidence is unknown" || { sp_teardown; return 1; }
  assert_eq "$(sp_got claude out)$(sp_got claude mail)" "" || { sp_teardown; return 1; }
  sp_teardown
}
