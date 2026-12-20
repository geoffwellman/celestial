# shellcheck shell=bash
# `cel agent regroup`: running agents move into their product's Rex session
# without a restart. Real receipts, real runtime processes and real /proc; only
# the Rex server is a fixture (tests/lib/fake-rex).
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"

_rg_setup() {
  RT="$(mktemp -d)"
  export CEL_REX_STATE="$RT/state" CEL_REX_BIN="$RT/bin/rex" CEL_MANIFEST="$RT/agents.yaml" CEL_MANIFEST_CACHE="$RT/cache"
  export FAKE_REX_DIR="$RT/rex" CEL_REVIEWERS_STATE="$RT/reviewers.json"
  WS="$RT/ws"
  mkdir -p "$RT/bin" "$WS/repos/widget" "$CEL_REX_STATE"
  cat > "$CEL_MANIFEST" <<YAML
agents:
  omp:
    bin: "$RT/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    model_flag: --model
YAML
  cat > "$WS/workspace.yaml" <<'YAML'
name: alpha
runtime: { orchestrator: omp }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
policy: { merge: self, pr: required }
YAML
  ln -s "$CEL_ROOT/tests/lib/fake-rex" "$RT/bin/rex"
  # the runtime takes a moment to reach its program, as it does on a loaded box: a read taken
  # in that moment sees the runtime script, not the agent's program
  printf '#!/bin/bash\nsleep 0.5\nexec sleep 300\n' > "$RT/bin/runtime"
  chmod +x "$RT/bin/runtime"
  RG_OLD_PATH="$PATH"; export PATH="$RT/bin:$PATH"
}
_rg_down() {
  local f
  for f in "$CEL_REX_STATE"/*.json; do
    [ -f "$f" ] && _rex_live "$f" || continue
    kill "$(jq -r .pid "$f")" 2>/dev/null || true
  done
  for f in $(jq -r '.pids[]?' "$FAKE_REX_DIR/state.json" 2>/dev/null); do kill "$f" 2>/dev/null || true; done
  export PATH="$RG_OLD_PATH"
  unset CEL_REX_STATE CEL_REX_BIN CEL_MANIFEST CEL_MANIFEST_CACHE FAKE_REX_DIR CEL_REVIEWERS_STATE FAKE_REX_CHILD_PID
  rm -rf "$RT"
}

# The layout before part 3: each agent in a session of its own. The product
# agent's label is the old one ("widget solo").
_rg_orch() { # <name>
  ( env_role=solo wsdir="$WS" _rex_launch "$1" omp "$WS/repos/widget" "widget solo" "env CEL_ROLE=solo" ) >/dev/null 2>&1
}
_rg_reviewer() { # <name> <pr>
  ( env_role=reviewer wsdir="$WS" repo=widget pr="$2" _rex_launch "$1" omp "$WS/repos/widget" "widget PR $2" "env CEL_ROLE=reviewer" ) >/dev/null 2>&1
}
# A reviewer launched the part 3 way: it opens in the product's session.
_rg_product_reviewer() { # <name> <pr>
  ( env_role=reviewer wsdir="$WS" repo=widget pr="$2" _REX_PRODUCT=widget _rex_launch "$1" omp "$WS/repos/widget" "widget PR $2" "env CEL_ROLE=reviewer" ) >/dev/null 2>&1
}
_rg_field() { jq -r "$2" "$CEL_REX_STATE/$1.json"; }
_rg_session_of_block() { # <block> -> the session that holds it, per Rex
  jq -r --arg b "$1" 'first(.sessions[] | select(any(.windows[].layers[].blocks[]; .block_id == $b)) | .session_id) // ""' "$FAKE_REX_DIR/state.json"
}
_rg_window_of_block() { # <block> -> its window id
  jq -r --arg b "$1" 'first(.sessions[].windows[] | select(any(.layers[].blocks[]; .block_id == $b)) | .window_id) // ""' "$FAKE_REX_DIR/state.json"
}
_rg_labels() { jq -r --arg s "$1" '.sessions[] | select(.session_id == $s) | .windows[].label' "$FAKE_REX_DIR/state.json"; }
_rg_has_session() { jq -e --arg s "$1" 'any(.sessions[]; .session_id == $s)' "$FAKE_REX_DIR/state.json" >/dev/null; }
_rg_session_label() { jq -r --arg s "$1" '.sessions[] | select(.session_id == $s) | .label' "$FAKE_REX_DIR/state.json"; }
_rg_calls_from() { tail -n +"$(( $1 + 1 ))" "$FAKE_REX_DIR/calls"; }
_rg_ncalls() { wc -l < "$FAKE_REX_DIR/calls" 2>/dev/null || echo 0; }
# Calls that change Rex: none may run in a dry run or a refusal.
_rg_mutations() { grep -E '^(window move|window rename|session rename|kill |new |window new|split |block close|window close)' || true; }
_rg_cmdline() { tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null; }
# The agent's program is reached in two steps: the launch script execs the runtime, and the
# runtime (tests' fixture: a script) execs `sleep 300`. A command read between the two is the
# runtime script, not the program, and differs from one read later (a CI-load flake: actual
# [sleep 300 ], expected [/bin/bash .../bin/runtime]). Wait for the program itself, for as
# long as the process is alive: a process that never gets there is the test's failure to
# report, not a time to guess.
_rg_settled_cmdline() { # <pid> -> its command, once its runtime has exec'd its program
  local c
  while kill -0 "$1" 2>/dev/null; do
    c="$(_rg_cmdline "$1")"
    [[ "$c" == "sleep 300 "* ]] && { printf '%s' "$c"; return 0; }
    sleep 0.05
  done
  _rg_cmdline "$1"
}

# Orchestrator in its own session, two reviewers in their own sessions, and
# an owner's window beside pr-8's agent window.
_rg_layout() {
  _rg_orch widget-orch
  _rg_reviewer widget-pr-7-review 7
  _rg_reviewer widget-pr-8-review 8
  local s8 wown
  s8="$(_rg_field widget-pr-8-review .rex_session)"
  wown="$("$CEL_REX_BIN" window new -s "$s8" owner --cwd "$RT" -- sleep 300)" || return 1
  jq -n --arg p7 "rex/$(_rg_field widget-pr-7-review .rex_session)/$(_rg_field widget-pr-7-review .rex_block)" \
    --arg p8 "rex/$s8/$(_rg_field widget-pr-8-review .rex_block)" \
    '[{workspace:"alpha", repo:"widget", pr:7, pane:$p7, agent:"widget-pr-7-review", backend:"rex"},
      {workspace:"alpha", repo:"widget", pr:8, pane:$p8, agent:"widget-pr-8-review", backend:"rex"}]' > "$CEL_REVIEWERS_STATE"
  jq '.agent_session = {value: "0b5e4c1a-2d3f-4e5a-9b8c-7d6e5f4a3b2c"}' "$CEL_REX_STATE/widget-orch.json" > "$RT/r" && mv "$RT/r" "$CEL_REX_STATE/widget-orch.json"
}

# A dry run and a refused run change nothing: receipts, registry, Rex state.
_rg_snapshot() {
  { cat "$CEL_REX_STATE"/*.json; cat "$CEL_REVIEWERS_STATE"; cat "$FAKE_REX_DIR/state.json"; } 2>/dev/null | sha256sum
}

test_regroup_moves_running_agents_into_their_product_session_without_restarting_them() {
  _rg_setup
  _rg_layout
  local P_O P_7 P_8 S_O S_7 S_8 B_O B_7 B_8 cmd_O cmd_7 cmd_8 start_O start_7 out rc=0 n
  P_O="$(_rg_field widget-orch .pid)"; P_7="$(_rg_field widget-pr-7-review .pid)"; P_8="$(_rg_field widget-pr-8-review .pid)"
  start_O="$(_rg_field widget-orch .pid_start)"; start_7="$(_rg_field widget-pr-7-review .pid_start)"
  cmd_O="$(_rg_settled_cmdline "$P_O")"; cmd_7="$(_rg_settled_cmdline "$P_7")"; cmd_8="$(_rg_settled_cmdline "$P_8")"
  S_O="$(_rg_field widget-orch .rex_session)"; S_7="$(_rg_field widget-pr-7-review .rex_session)"; S_8="$(_rg_field widget-pr-8-review .rex_session)"
  B_O="$(_rg_field widget-orch .rex_block)"; B_7="$(_rg_field widget-pr-7-review .rex_block)"; B_8="$(_rg_field widget-pr-8-review .rex_block)"
  n="$(_rg_ncalls)"
  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "regroup failed: $out"; _rg_down; return 1; }
  assert_contains "$out" "moved widget-pr-7-review"

  # the orchestrator's own session is adopted and renamed: same id, product label
  assert_eq "$(_rg_session_label "$S_O")" widget || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch '[.rex_session, .rex_scope, .rex_host, .product, .pane_id] | join(" ")')" \
    "$S_O window widget widget rex/$S_O/$B_O" || { _rg_down; return 1; }
  assert_eq "$(_rg_labels "$S_O" | grep -c '^widget-orch$')" 1 || { echo 'the orchestrator window was not renamed'; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch .rex_window)" "$(_rg_window_of_block "$B_O")" || { _rg_down; return 1; }

  # moved reviewers: same process, receipts in the product session, window ids read back
  local k
  for k in "widget-pr-7-review $B_7" "widget-pr-8-review $B_8"; do
    set -- $k
    assert_eq "$(_rg_session_of_block "$2")" "$S_O" || { echo "$1 is not in the product session"; _rg_down; return 1; }
    assert_eq "$(_rg_field "$1" '[.rex_scope, .rex_host, .product, .pane_id] | join(" ")')" \
      "window widget widget rex/$S_O/$2" || { echo "$1 receipt"; _rg_down; return 1; }
    assert_eq "$(_rg_field "$1" .rex_window)" "$(_rg_window_of_block "$2")" || { echo "$1 window"; _rg_down; return 1; }
  done
  assert_eq "$(_rg_field widget-orch .pid)" "$P_O" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review .pid)" "$P_7" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review .pid_start)" "$start_7" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch .pid_start)" "$start_O" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch .agent_session.value)" "0b5e4c1a-2d3f-4e5a-9b8c-7d6e5f4a3b2c" || { _rg_down; return 1; }
  assert_eq "$(_rg_cmdline "$P_O")" "$cmd_O" || { _rg_down; return 1; }
  assert_eq "$(_rg_cmdline "$P_7")" "$cmd_7" || { _rg_down; return 1; }
  assert_eq "$(_rg_cmdline "$P_8")" "$cmd_8" || { _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-8-review.json" || { echo 'pr-8 died'; _rg_down; return 1; }

  # the reviewer's registry row follows its pane
  assert_eq "$(jq -r '.[] | select(.pr == 7) | .pane' "$CEL_REVIEWERS_STATE")" "rex/$S_O/$B_7" || { _rg_down; return 1; }

  # the emptied old session goes; the one holding an owner's window stays with it
  _rg_has_session "$S_7" && { echo 'the empty old session of pr-7 is still there'; _rg_down; return 1; }
  _rg_has_session "$S_8" || { echo "the owner's session was closed"; _rg_down; return 1; }
  assert_eq "$(_rg_labels "$S_8")" owner || { _rg_down; return 1; }

  # nothing was restarted: no new window, split or block close, and no kill but the empty session
  local calls; calls="$(_rg_calls_from "$n" | _rg_mutations)"
  ! grep -qE '^(new |window new|split |block close)' <<<"$calls" || { echo "an agent was restarted: $calls"; _rg_down; return 1; }
  ! grep -qE "^kill ($S_O|$S_8)$" <<<"$calls" || { echo 'a kept session was killed'; _rg_down; return 1; }
  grep -qx "kill $S_7" <<<"$calls" || { echo 'the empty session was not killed'; _rg_down; return 1; }
  _rg_down
}

test_regroup_dry_run_changes_nothing() {
  _rg_setup
  _rg_layout
  local before after n out rc=0
  before="$(_rg_snapshot)"; n="$(_rg_ncalls)"
  out="$( (cmd_regroup --dry-run) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "dry run failed: $out"; _rg_down; return 1; }
  assert_contains "$out" "widget-pr-7-review" || { _rg_down; return 1; }
  after="$(_rg_snapshot)"
  assert_eq "$after" "$before" || { echo 'a dry run changed state'; _rg_down; return 1; }
  [ -z "$(_rg_calls_from "$n" | _rg_mutations)" ] || { echo 'a dry run changed Rex'; _rg_down; return 1; }
  [ ! -e "$CEL_REX_STATE/regroup" ] || { echo 'a dry run wrote a record'; _rg_down; return 1; }
  _rg_down
}

# The way the owner runs it: `cel agent regroup` loads only lib/rex.sh, so the
# plan must find each reviewer's product without the libraries this file loads.
test_regroup_dry_run_through_cel_plans_the_reviewers_by_their_repos_product() {
  _rg_setup
  _rg_layout
  local out rc=0
  out="$("$CEL_ROOT/bin/cel" agent regroup --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "dry run failed: $out"; _rg_down; return 1; }
  case "$out" in *'command not found'*) echo "$out"; _rg_down; return 1 ;; esac
  assert_contains "$out" "widget-pr-7-review" || { _rg_down; return 1; }
  _rg_down
}

# A real regroup and its undo, the way the owner runs them: the reviewer registry
# follows each moved window there and back (reviewers_rows and reviewers_update,
# which `cel agent regroup` has to load for itself).
test_regroup_and_undo_through_cel_move_the_reviewer_registry_with_the_window() {
  _rg_setup
  _rg_layout
  local S_O B_7 out rc=0 rec
  S_O="$(_rg_field widget-orch .rex_session)"; B_7="$(_rg_field widget-pr-7-review .rex_block)"
  out="$("$CEL_ROOT/bin/cel" agent regroup 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "regroup failed: $out"; _rg_down; return 1; }
  case "$out" in *'command not found'*) echo "$out"; _rg_down; return 1 ;; esac
  assert_eq "$(jq -r '.[] | select(.pr == 7) | .pane' "$CEL_REVIEWERS_STATE")" "rex/$S_O/$B_7" || { echo "$out"; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json 2>/dev/null | head -1)"
  [ -n "$rec" ] || { echo 'no record of the regroup'; _rg_down; return 1; }
  rc=0; out="$("$CEL_ROOT/bin/cel" agent regroup --undo "$rec" 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "undo failed: $out"; _rg_down; return 1; }
  case "$out" in *'command not found'*) echo "$out"; _rg_down; return 1 ;; esac
  assert_eq "$(jq -r '.[] | select(.pr == 7) | .pane' "$CEL_REVIEWERS_STATE")" \
    "rex/$(_rg_field widget-pr-7-review .rex_session)/$B_7" || { _rg_down; return 1; }
  [ "$(_rg_field widget-pr-7-review .rex_session)" != "$S_O" ] || { echo 'undo left pr-7 in the product session'; _rg_down; return 1; }
  _rg_down
}

# The undo puts each moved window back where it came from: pr-8's session, which the
# owner's window kept, is still there and takes it back; pr-7's, which the regroup
# closed, cannot come back under its id, so a session is reopened under its label.
test_regroup_undo_puts_each_moved_agent_back_in_its_session_or_a_reopened_one() {
  _rg_setup
  _rg_layout
  local S_O S_7 S_8 P_7 P_8 P_O rec out rc=0 s7
  S_O="$(_rg_field widget-orch .rex_session)"; S_7="$(_rg_field widget-pr-7-review .rex_session)"; S_8="$(_rg_field widget-pr-8-review .rex_session)"
  P_O="$(_rg_field widget-orch .pid)"; P_7="$(_rg_field widget-pr-7-review .pid)"; P_8="$(_rg_field widget-pr-8-review .pid)"
  ( cmd_regroup ) >/dev/null 2>&1 || { echo 'the regroup itself failed'; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json 2>/dev/null | head -1)"
  [ -n "$rec" ] || { echo 'no record of the regroup'; _rg_down; return 1; }
  assert_eq "$(jq -c '[.closed[].session]' "$rec")" "[\"$S_7\"]" || { echo 'the record does not name the session the regroup closed'; _rg_down; return 1; }
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "undo failed: $out"; _rg_down; return 1; }

  # the adopted session is the orchestrator's again, under its old label and window label
  assert_eq "$(_rg_session_label "$S_O")" widget-orch || { _rg_down; return 1; }
  assert_eq "$(_rg_labels "$S_O")" "widget solo" || { echo 'the orchestrator window label was not restored'; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch '[.rex_scope, (.rex_host // "-"), (.product // "-"), .rex_session] | join(" ")')" \
    "session - - $S_O" || { _rg_down; return 1; }
  [ ! -e "$CEL_REX_STATE/product-sessions/alpha__widget.json" ] || { echo 'the product record was kept'; _rg_down; return 1; }

  # pr-8 is back in the very session it left, beside the owner's window
  local blk8; blk8="$(_rg_field widget-pr-8-review .rex_block)"
  assert_eq "$(_rg_session_of_block "$blk8")" "$S_8" || { echo 'pr-8 is not back in its own session'; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-8-review '[.rex_scope, (.rex_host // "-"), .rex_session, .pane_id] | join(" ")')" \
    "session - $S_8 rex/$S_8/$blk8" || { echo 'pr-8 receipt'; _rg_down; return 1; }
  assert_eq "$(_rg_labels "$S_8" | sort | tr '\n' '|')" "owner|widget PR 8|" || { echo "pr-8's session: $(_rg_labels "$S_8" | tr '\n' '|')"; _rg_down; return 1; }
  assert_contains "$out" "moved widget-pr-8-review back into its session $S_8" || { _rg_down; return 1; }

  # pr-7's closed session is reopened under its label, with a new id, and the undo says so
  local blk7; blk7="$(_rg_field widget-pr-7-review .rex_block)"; s7="$(_rg_session_of_block "$blk7")"
  [ -n "$s7" ] && [ "$s7" != "$S_O" ] && [ "$s7" != "$S_7" ] || { echo 'pr-7 is not in a reopened session'; _rg_down; return 1; }
  assert_eq "$(_rg_session_label "$s7")" widget-pr-7-review || { _rg_down; return 1; }
  assert_eq "$(_rg_labels "$s7")" "widget PR 7" || { echo 'pr-7 window label'; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review '[.rex_scope, (.rex_host // "-"), .rex_session, .pane_id] | join(" ")')" \
    "session - $s7 rex/$s7/$blk7" || { echo 'pr-7 receipt'; _rg_down; return 1; }
  assert_contains "$out" "reopened as widget-pr-7-review: this regroup closed its session $S_7" || { _rg_down; return 1; }
  # the registry follows the moved reviewers back to their panes
  assert_eq "$(jq -r '.[] | select(.pr == 7) | .pane' "$CEL_REVIEWERS_STATE")" "rex/$s7/$blk7" || { _rg_down; return 1; }
  assert_eq "$(jq -r '.[] | select(.pr == 8) | .pane' "$CEL_REVIEWERS_STATE")" "rex/$S_8/$blk8" || { _rg_down; return 1; }
  # processes are unchanged
  assert_eq "$(_rg_field widget-orch .pid)" "$P_O" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review .pid)" "$P_7" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-8-review .pid)" "$P_8" || { _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" && _rex_live "$CEL_REX_STATE/widget-pr-8-review.json" \
    && _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo 'an agent died in undo'; _rg_down; return 1; }
  # a second undo of the same record is refused
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" && { echo 'a record was undone twice'; _rg_down; return 1; }
  assert_contains "$out" "already" || { _rg_down; return 1; }
  _rg_down
}

test_regroup_skips_an_agent_mid_launch_and_says_so() {
  _rg_setup
  _rg_layout
  local S_7 S_8 P_7 out rc=0
  S_7="$(_rg_field widget-pr-7-review .rex_session)"; S_8="$(_rg_field widget-pr-8-review .rex_session)"
  # a launch in progress holds pr-7's receipt lock
  exec {hold}>"$CEL_REX_STATE/widget-pr-7-review.json.lock"; flock "$hold"
  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  exec {hold}>&-
  [ "$rc" = 0 ] || { echo "regroup failed: $out"; _rg_down; return 1; }
  assert_contains "$out" "skipped widget-pr-7-review" || { _rg_down; return 1; }
  assert_contains "$out" "mid-launch" || { _rg_down; return 1; }
  # the skipped agent is untouched: still in its own session, receipt unchanged
  assert_eq "$(_rg_field widget-pr-7-review '[.rex_scope, .rex_session] | join(" ")')" "session $S_7" || { _rg_down; return 1; }
  _rg_has_session "$S_7" || { echo 'the skipped agent lost its session'; _rg_down; return 1; }
  # the others were moved
  assert_eq "$(_rg_field widget-pr-8-review .rex_scope)" window || { echo 'pr-8 was not moved'; _rg_down; return 1; }
  _rg_down
}

test_regroup_moves_the_orchestrator_into_an_existing_product_session() {
  _rg_setup
  _rg_product_reviewer widget-pr-7-review 7
  local P rec_before
  P="$(_rg_field widget-pr-7-review .rex_session)"
  [ "$(_rg_session_label "$P")" = widget ] || { echo 'fixture: no product session'; _rg_down; return 1; }
  _rg_orch widget-orch
  local S_O P_O out rc=0 n
  S_O="$(_rg_field widget-orch .rex_session)"; P_O="$(_rg_field widget-orch .pid)"
  rec_before="$(cat "$CEL_REX_STATE/product-sessions/alpha__widget.json")"
  n="$(_rg_ncalls)"
  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "regroup failed: $out"; _rg_down; return 1; }
  # the orchestrator joins the recorded session, which keeps its id and label
  assert_eq "$(_rg_field widget-orch '[.rex_session, .rex_scope, .rex_host, .product] | join(" ")')" "$P window widget widget" || { _rg_down; return 1; }
  assert_eq "$(_rg_session_label "$P")" widget || { _rg_down; return 1; }
  assert_eq "$(_rg_labels "$P" | sort | tr '\n' ' ')" "$(printf 'widget-pr-7-review\nwidget-orch\n' | sort | tr '\n' ' ')" || { echo "labels: $(_rg_labels "$P")"; _rg_down; return 1; }
  _rg_has_session "$S_O" && { echo "the orchestrator's old session is still there"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch .pid)" "$P_O" || { _rg_down; return 1; }
  assert_eq "$(cat "$CEL_REX_STATE/product-sessions/alpha__widget.json")" "$rec_before" || { echo 'the product record changed'; _rg_down; return 1; }
  ! grep -q '^session rename' <<<"$(_rg_calls_from "$n")" || { echo 'the recorded session was renamed'; _rg_down; return 1; }
  _rg_down
}

# BOTH SESSIONS THERE, as on a box whose agents started before product sessions: the
# product's recorded session `widget`, holding a reviewer, and the orchestrator's own
# `widget-orch`, holding the orchestrator and, joined into it before any record, the lead
# and a lane - their windows under the old labels. Sets S_P and S_O.
_rg_both() {
  mkdir -p "$WS/.cel/solo/widget/docs"
  _rg_orch widget-orch
  S_O="$(_rg_field widget-orch .rex_session)"
  ( env_role=lead wsdir="$WS" _REX_PRODUCT=widget _rex_launch widget-lead omp "$WS/repos/widget" "widget lead" "env CEL_ROLE=lead" ) >/dev/null 2>&1 || return 1
  ( env_role=solo wsdir="$WS" _REX_PRODUCT=widget _rex_launch widget-docs omp "$WS/.cel/solo/widget/docs" "widget/docs solo" "env CEL_ROLE=solo" ) >/dev/null 2>&1 || return 1
  [ "$(_rg_field widget-lead .rex_session)" = "$S_O" ] && [ "$(_rg_field widget-docs .rex_session)" = "$S_O" ] || return 1
  "$CEL_REX_BIN" window rename "$(_rg_field widget-lead .rex_window)" "widget lead" -s "$S_O" >/dev/null || return 1
  "$CEL_REX_BIN" window rename "$(_rg_field widget-docs .rex_window)" "widget/docs solo" -s "$S_O" >/dev/null || return 1
  S_P="$("$CEL_REX_BIN" new widget --cwd "$RT" --window placeholder -- sleep 300 | jq -r .session_id)" || return 1
  rex_product_session_write alpha widget "$S_P" widget created || return 1
  _rg_product_reviewer widget-pr-7-review 7
  [ "$(_rg_field widget-pr-7-review .rex_session)" = "$S_P" ] || return 1
  "$CEL_REX_BIN" window close -s "$S_P" "$(jq -r --arg s "$S_P" '.sessions[] | select(.session_id == $s) | .windows[] | select(.label == "placeholder") | .window_id' "$FAKE_REX_DIR/state.json")" >/dev/null
}

# The live box's shape: after the regroup the product has ONE session, the recorded one,
# named for it, every agent window in it named for its agent, and the emptied widget-orch
# closed. The dry run says all of it first. The undo reopens widget-orch once, under its
# label, puts the three back in it with their window labels and receipts as they were, and
# says the session id is new.
test_regroup_with_both_product_sessions_leaves_one_named_for_the_product() {
  _rg_setup
  local S_P S_O out rc=0 n a rec S_N p_o p_l p_d
  _rg_both || { echo 'fixture: the two sessions were not set up'; _rg_down; return 1; }
  p_o="$(_rg_field widget-orch .pid)"; p_l="$(_rg_field widget-lead .pid)"; p_d="$(_rg_field widget-docs .pid)"
  n="$(_rg_ncalls)"
  out="$( (cmd_regroup --dry-run) 2>&1 )" || { echo "dry run failed: $out"; _rg_down; return 1; }
  for a in widget-orch widget-lead widget-docs; do
    assert_contains "$out" "would move $a from session $S_O into widget" || { _rg_down; return 1; }
  done
  assert_contains "$out" "would close session $S_O (widget-orch): each of its 3 window(s) moves" || { echo "$out"; _rg_down; return 1; }
  [ -z "$(_rg_calls_from "$n" | _rg_mutations)" ] || { echo 'the dry run changed Rex'; _rg_down; return 1; }

  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "regroup failed: $out"; _rg_down; return 1; }
  assert_eq "$(jq -r '[.sessions[] | .label] | join(" ")' "$FAKE_REX_DIR/state.json")" widget || { echo "sessions: $(jq -c '[.sessions[] | .label]' "$FAKE_REX_DIR/state.json")"; _rg_down; return 1; }
  _rg_has_session "$S_O" && { echo 'widget-orch is still there'; _rg_down; return 1; }
  assert_eq "$(_rg_labels "$S_P" | sort | tr '\n' ' ')" "widget-docs widget-lead widget-orch widget-pr-7-review " || { _rg_down; return 1; }
  for a in widget-orch widget-lead widget-docs; do
    assert_eq "$(_rg_field "$a" '[.rex_session, .rex_scope, .rex_host, .product] | join(" ")')" "$S_P window widget widget" || { echo "$a receipt"; _rg_down; return 1; }
  done
  assert_eq "$(_rg_field widget-orch .pid) $(_rg_field widget-lead .pid) $(_rg_field widget-docs .pid)" "$p_o $p_l $p_d" || { _rg_down; return 1; }
  assert_contains "$out" "closed session $S_O (widget-orch)" || { _rg_down; return 1; }
  ! grep -q '^session rename' <<<"$(_rg_calls_from "$n")" || { echo 'the recorded session was renamed'; _rg_down; return 1; }

  rec="$(ls "$CEL_REX_STATE"/regroup/*.json 2>/dev/null | head -1)"
  rc=0; out="$( (cmd_regroup --undo "$rec") 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "undo failed: $out"; _rg_down; return 1; }
  S_N="$(_rg_field widget-orch .rex_session)"
  [ "$S_N" != "$S_O" ] && [ "$S_N" != "$S_P" ] || { echo 'the orchestrator is not in a reopened session'; _rg_down; return 1; }
  assert_eq "$(_rg_session_label "$S_N")" widget-orch || { _rg_down; return 1; }
  assert_eq "$(_rg_labels "$S_N" | sort | tr '\n' '|')" "widget lead|widget solo|widget/docs solo|" || { echo "reopened: $(_rg_labels "$S_N" | tr '\n' '|')"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch '[.rex_session, .rex_scope, (.rex_host // "-"), (.product // "-")] | join(" ")')" "$S_N session - -" || { _rg_down; return 1; }
  for a in widget-lead widget-docs; do
    assert_eq "$(_rg_field "$a" '[.rex_session, .rex_scope, .rex_host, .product, .rex_window] | join(" ")')" \
      "$S_N window widget-orch widget $(_rg_window_of_block "$(_rg_field "$a" .rex_block)")" || { echo "$a receipt after undo"; _rg_down; return 1; }
  done
  assert_eq "$(_rg_labels "$S_P")" widget-pr-7-review || { _rg_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 2 || { _rg_down; return 1; }
  assert_contains "$out" "reopened as widget-orch: this regroup closed its session $S_O, and Rex cannot bring a session id back" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch .pid) $(_rg_field widget-lead .pid) $(_rg_field widget-docs .pid)" "$p_o $p_l $p_d" || { _rg_down; return 1; }
  _rg_down
}

# AN UNDO RUN AGAIN JOINS THE SESSION ITS FIRST RUN REOPENED. The regroup closes
# widget-orch, which held the orchestrator, the lead and a lane. The first undo skips the
# lead (its launch holds its receipt), reopens widget-orch for the other two, and stays
# open. The rerun puts the lead beside them: one reopened session, one widget-orch in Rex.
test_regroup_undo_run_again_after_a_skip_joins_the_session_the_first_run_reopened() {
  _rg_setup
  local S_P S_O out rc=0 rec S_N hold p_o p_l p_d
  _rg_both || { echo 'fixture: the two sessions were not set up'; _rg_down; return 1; }
  p_o="$(_rg_field widget-orch .pid)"; p_l="$(_rg_field widget-lead .pid)"; p_d="$(_rg_field widget-docs .pid)"
  ( cmd_regroup ) >/dev/null 2>&1 || { echo 'the regroup itself failed'; _rg_down; return 1; }
  _rg_has_session "$S_O" && { echo 'fixture: the regroup kept widget-orch'; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json | head -1)"
  exec {hold}>"$CEL_REX_STATE/widget-lead.json.lock"; flock "$hold"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" || rc=$?
  exec {hold}>&-
  [ "$rc" != 0 ] || { echo "an undo that skipped an agent said it was done: $out"; _rg_down; return 1; }
  assert_contains "$out" "skipped widget-lead" || { _rg_down; return 1; }
  S_N="$(_rg_field widget-orch .rex_session)"
  [ "$S_N" != "$S_O" ] && [ "$S_N" != "$S_P" ] || { echo 'fixture: the first undo reopened no session'; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-docs .rex_session) $(_rg_field widget-lead .rex_session)" "$S_N $S_P" || { _rg_down; return 1; }

  rc=0; out="$( (cmd_regroup --undo "$rec") 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "the undo run again failed: $out"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-lead .rex_session)" "$S_N" || { echo "the lead was put in another session: $out"; _rg_down; return 1; }
  assert_eq "$(_rg_labels "$S_N" | sort | tr '\n' '|')" "widget lead|widget solo|widget/docs solo|" || { echo "reopened: $(_rg_labels "$S_N" | tr '\n' '|')"; _rg_down; return 1; }
  assert_eq "$(jq '[.sessions[] | select(.label == "widget-orch")] | length' "$FAKE_REX_DIR/state.json")" 1 \
    || { echo "widget-orch sessions: $(jq -c '[.sessions[] | [.session_id, .label]]' "$FAKE_REX_DIR/state.json")"; _rg_down; return 1; }
  assert_contains "$out" "moved widget-lead back into session $S_N (widget-orch), beside the others that left $S_O" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch .pid) $(_rg_field widget-lead .pid) $(_rg_field widget-docs .pid)" "$p_o $p_l $p_d" || { _rg_down; return 1; }
  _rg_down
}

# THE SESSION THE FIRST RUN REOPENED IS GONE BY THE RERUN: it is not joined, one new
# widget-orch is opened for the agents still to come back, and the record names it, so a
# third run (after a second skip) puts the last agent there too, opening nothing.
test_regroup_undo_run_again_opens_one_session_when_the_reopened_one_is_gone() {
  _rg_setup
  local S_P S_O out rc=0 rec R1 R2 h1 h2 n
  _rg_both || { echo 'fixture: the two sessions were not set up'; _rg_down; return 1; }
  ( cmd_regroup ) >/dev/null 2>&1 || { echo 'the regroup itself failed'; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json | head -1)"
  exec {h1}>"$CEL_REX_STATE/widget-lead.json.lock"; flock "$h1"
  exec {h2}>"$CEL_REX_STATE/widget-docs.json.lock"; flock "$h2"
  ( cmd_regroup --undo "$rec" ) >/dev/null 2>&1 && { echo 'an undo that skipped two agents said it was done'; exec {h1}>&- {h2}>&-; _rg_down; return 1; }
  exec {h1}>&-
  R1="$(_rg_field widget-orch .rex_session)"
  assert_eq "$(_rg_session_label "$R1")" widget-orch || { echo 'fixture: the first undo reopened no widget-orch'; exec {h2}>&-; _rg_down; return 1; }
  "$CEL_REX_BIN" kill "$R1" >/dev/null || { echo 'fixture: the reopened session could not be closed'; exec {h2}>&-; _rg_down; return 1; }

  n="$(_rg_ncalls)"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" && { echo "an undo that skipped widget-docs said it was done: $out"; exec {h2}>&-; _rg_down; return 1; }
  exec {h2}>&-
  R2="$(_rg_field widget-lead .rex_session)"
  [ "$R2" != "$R1" ] && [ "$R2" != "$S_P" ] && [ "$R2" != "$S_O" ] || { echo "the lead is not in a new session: $out"; _rg_down; return 1; }
  assert_eq "$(_rg_session_label "$R2")" widget-orch || { _rg_down; return 1; }
  assert_contains "$out" "moved widget-lead back into session $R2, reopened as widget-orch" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-docs .rex_session)" "$S_P" || { echo 'the skipped lane moved'; _rg_down; return 1; }

  rc=0; out="$( (cmd_regroup --undo "$rec") 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "the third undo run failed: $out"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-docs .rex_session)" "$R2" || { echo "the lane was not put beside the lead: $out"; _rg_down; return 1; }
  assert_eq "$(_rg_calls_from "$n" | grep -c '^new ')" 1 || { echo "sessions opened: $(_rg_calls_from "$n" | grep '^new ')"; _rg_down; return 1; }
  assert_eq "$(jq '[.sessions[] | select(.label == "widget-orch")] | length' "$FAKE_REX_DIR/state.json")" 1 \
    || { echo "widget-orch sessions: $(jq -c '[.sessions[] | [.session_id, .label]]' "$FAKE_REX_DIR/state.json")"; _rg_down; return 1; }
  _rg_down
}

# After an undo of the _rg_both regroup: Rex lists the recorded widget and ONE widget-orch
# (S_N), and no other session; the three agents that left widget-orch are back in it, its
# windows are theirs alone under their old labels, and their processes are the ones they
# were. Says what is wrong.
_rg_back_in_one_session() { # <pids "orch lead docs"> -> S_N
  local a st="$FAKE_REX_DIR/state.json"
  S_N="$(jq -r '[.sessions[] | select(.label == "widget-orch") | .session_id] | if length == 1 then .[0] else "" end' "$st")"
  [ -n "$S_N" ] && [ "$(jq '.sessions | length' "$st")" = 2 ] \
    || { echo "sessions: $(jq -c '[.sessions[] | [.session_id, .label, [.windows[]?.label]]]' "$st")"; return 1; }
  for a in widget-orch widget-lead widget-docs; do
    [ "$(_rg_session_of_block "$(_rg_field "$a" .rex_block)")" = "$S_N" ] && [ "$(_rg_field "$a" .rex_session)" = "$S_N" ] \
      || { echo "$a is not back in $S_N"; return 1; }
  done
  [ "$(_rg_labels "$S_N" | sort | tr '\n' '|')" = "widget lead|widget solo|widget/docs solo|" ] \
    || { echo "$S_N holds: $(_rg_labels "$S_N" | tr '\n' '|')"; return 1; }
  [ "$(_rg_field widget-orch .pid) $(_rg_field widget-lead .pid) $(_rg_field widget-docs .pid)" = "$1" ] \
    || { echo 'an agent was restarted'; return 1; }
}
_rg_first_undo_window() { # <record> -> the window of the first agent its undo moves
  _rg_window_of_block "$(jq -r 'first(.moves[] | select(.action == "move")) | .block' "$1")"
}

# AN UNDO STEP THAT FAILS LEAVES NO SESSION BEHIND. The regroup closed widget-orch; the undo
# reopens it for the first agent, and Rex refuses to move that agent's window into it. The
# session holds only its placeholder, so it is closed again: Rex lists no widget-orch. The
# undo run again opens one widget-orch and puts all three agents back in it.
test_regroup_undo_step_that_fails_closes_the_session_it_opened() {
  _rg_setup
  local S_P S_O S_N out rc=0 rec pids
  _rg_both || { echo 'fixture: the two sessions were not set up'; _rg_down; return 1; }
  pids="$(_rg_field widget-orch .pid) $(_rg_field widget-lead .pid) $(_rg_field widget-docs .pid)"
  ( cmd_regroup ) >/dev/null 2>&1 || { echo 'the regroup itself failed'; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json | head -1)"
  _rg_first_undo_window "$rec" > "$FAKE_REX_DIR/fail.window-move"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" && { echo "an undo whose window move was refused said it was done: $out"; _rg_down; return 1; }
  rm -f "$FAKE_REX_DIR/fail.window-move"
  assert_contains "$out" "Rex refused to move" || { _rg_down; return 1; }
  assert_eq "$(jq '[.sessions[] | select(.label == "widget-orch")] | length' "$FAKE_REX_DIR/state.json")" 0 \
    || { echo "the failed step left a session: $(jq -c '[.sessions[] | [.session_id, .label, [.windows[]?.label]]]' "$FAKE_REX_DIR/state.json")"; _rg_down; return 1; }

  out="$( (cmd_regroup --undo "$rec") 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "the undo run again failed: $out"; _rg_down; return 1; }
  _rg_back_in_one_session "$pids" || { echo "$out"; _rg_down; return 1; }
  _rg_down
}

# A STEP THAT DIES WITH ITS SESSION OPEN LEAVES IT TO THE RERUN. The undo reopens widget-orch
# and records it before it puts anything in it; the step dies at the first window move. Rex
# lists one widget-orch, holding only its placeholder. The undo run again puts all three agents
# in that very session, opens none, and the placeholder goes.
test_regroup_undo_run_again_after_a_step_died_puts_the_agents_in_the_session_it_opened() {
  _rg_setup
  local S_P S_O S_N out rc=0 rec pids R n
  _rg_both || { echo 'fixture: the two sessions were not set up'; _rg_down; return 1; }
  pids="$(_rg_field widget-orch .pid) $(_rg_field widget-lead .pid) $(_rg_field widget-docs .pid)"
  ( cmd_regroup ) >/dev/null 2>&1 || { echo 'the regroup itself failed'; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json | head -1)"
  _rg_first_undo_window "$rec" > "$FAKE_REX_DIR/crash.window-move"
  ( cmd_regroup --undo "$rec" ) >/dev/null 2>&1 && { echo 'an undo whose step died said it was done'; _rg_down; return 1; }
  rm -f "$FAKE_REX_DIR/crash.window-move"
  R="$(jq -r '[.sessions[] | select(.label == "widget-orch") | .session_id] | if length == 1 then .[0] else "" end' "$FAKE_REX_DIR/state.json")"
  [ -n "$R" ] && [ "$(jq --arg s "$R" '[.sessions[] | select(.session_id == $s) | .windows[]] | length' "$FAKE_REX_DIR/state.json")" = 1 ] \
    || { echo "fixture: the step did not die with one widget-orch holding its placeholder: $(jq -c '[.sessions[] | [.session_id, .label, [.windows[]?.label]]]' "$FAKE_REX_DIR/state.json")"; _rg_down; return 1; }

  n="$(_rg_ncalls)"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "the undo run again failed: $out"; _rg_down; return 1; }
  _rg_back_in_one_session "$pids" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$S_N" "$R" || { echo 'the agents were not put in the session the step opened'; _rg_down; return 1; }
  assert_eq "$(_rg_calls_from "$n" | grep -c '^new ')" 0 || { echo "sessions opened: $(_rg_calls_from "$n" | grep '^new ')"; _rg_down; return 1; }
  assert_contains "$out" "into session $R, reopened as widget-orch" || { _rg_down; return 1; }
  _rg_down
}

# A SESSION WHOSE ID THE UNDO NEVER HEARD IS STILL ITS OWN. Rex opens widget-orch but the
# answer to `rex new` is lost, and Rex refuses to close that session again, so the undo stops
# with it open and its id unrecorded. Its one window is the placeholder the undo labelled for
# that step before it asked: the undo run again finds it there, puts all three agents in it,
# and opens none.
test_regroup_undo_run_again_puts_the_agents_in_a_session_whose_opening_answer_was_lost() {
  _rg_setup
  local S_P S_O S_N out rc=0 rec pids R n
  _rg_both || { echo 'fixture: the two sessions were not set up'; _rg_down; return 1; }
  pids="$(_rg_field widget-orch .pid) $(_rg_field widget-lead .pid) $(_rg_field widget-docs .pid)"
  ( cmd_regroup ) >/dev/null 2>&1 || { echo 'the regroup itself failed'; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json | head -1)"
  printf widget-orch > "$FAKE_REX_DIR/fail.new"; printf widget-orch > "$FAKE_REX_DIR/fail.kill"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" && { echo "an undo whose session never opened said it was done: $out"; _rg_down; return 1; }
  rm -f "$FAKE_REX_DIR/fail.new" "$FAKE_REX_DIR/fail.kill"
  assert_contains "$out" "Rex did not open a session" || { _rg_down; return 1; }
  R="$(jq -r '[.sessions[] | select(.label == "widget-orch") | .session_id] | if length == 1 then .[0] else "" end' "$FAKE_REX_DIR/state.json")"
  [ -n "$R" ] || { echo "fixture: Rex did not keep the one widget-orch it opened: $(jq -c '[.sessions[] | [.session_id, .label]]' "$FAKE_REX_DIR/state.json")"; _rg_down; return 1; }
  [ "$(jq -r '[.moves[].undo_pending.session // empty] | length' "$rec")" = 0 ] || { echo 'fixture: the record named the session'; _rg_down; return 1; }

  n="$(_rg_ncalls)"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "the undo run again failed: $out"; _rg_down; return 1; }
  _rg_back_in_one_session "$pids" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$S_N" "$R" || { echo 'the agents were not put in the session the first run opened'; _rg_down; return 1; }
  assert_eq "$(_rg_calls_from "$n" | grep -c '^new ')" 0 || { echo "sessions opened: $(_rg_calls_from "$n" | grep '^new ')"; _rg_down; return 1; }
  _rg_down
}

# AN AGENT WHOSE WINDOW ALSO HOLDS AN OWNER'S PANE STAYS, AND SO DOES ITS SESSION. The
# owner split a pane into the lead's window in widget-orch: a window move would carry it,
# so the lead is skipped with a warning that names widget-orch as staying, and the dry run
# says widget-orch would be kept. The orchestrator and the lane still move.
test_regroup_keeps_the_orch_session_whose_agent_window_holds_an_owners_pane() {
  _rg_setup
  local S_P S_O out rc=0 W_L
  _rg_both || { echo 'fixture: the two sessions were not set up'; _rg_down; return 1; }
  W_L="$(_rg_field widget-lead .rex_window)"
  jq --arg w "$W_L" '(.sessions[].windows[] | select(.window_id == $w) | .layers[0].blocks) += [{block_id:"blk:owner-pane",label:"shell"}]' \
    "$FAKE_REX_DIR/state.json" > "$FAKE_REX_DIR/s.tmp" && mv "$FAKE_REX_DIR/s.tmp" "$FAKE_REX_DIR/state.json"
  out="$( (cmd_regroup --dry-run) 2>&1 )" || { echo "dry run failed: $out"; _rg_down; return 1; }
  assert_contains "$out" "skipped widget-lead: its window holds another block as well (an owner's pane), and a window move would carry it, so session $S_O (widget-orch) stays" \
    || { echo "$out"; _rg_down; return 1; }
  assert_contains "$out" "would keep session $S_O (widget-orch): 1 window(s) in it do not move" || { echo "$out"; _rg_down; return 1; }
  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "regroup failed: $out"; _rg_down; return 1; }
  _rg_has_session "$S_O" || { echo 'widget-orch was closed with the owner pane in it'; _rg_down; return 1; }
  assert_eq "$(_rg_labels "$S_O")" "widget lead" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-lead .rex_session)" "$S_O" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch .rex_session) $(_rg_field widget-docs .rex_session)" "$S_P $S_P" || { _rg_down; return 1; }
  assert_contains "$out" "kept session $S_O (widget-orch): it still holds 1 window(s) no move took" || { echo "$out"; _rg_down; return 1; }
  _rg_down
}

test_regroup_refuses_when_rex_or_a_receipt_cannot_be_read() {
  local case out rc snap
  for case in receipt rex; do
    _rg_setup
    _rg_layout
    snap="$(_rg_snapshot)"
    if [ "$case" = receipt ]; then printf '{not json' > "$CEL_REX_STATE/broken.json"
    else touch "$FAKE_REX_DIR/down"; fi
    local n; n="$(_rg_ncalls)"
    rc=0; out="$( (cmd_regroup) 2>&1 )" || rc=$?
    [ "$rc" != 0 ] || { echo "$case: regroup did not refuse: $out"; _rg_down; return 1; }
    assert_contains "$out" "nothing changed" || { echo "$case: refusal did not say nothing changed: $out"; _rg_down; return 1; }
    [ -z "$(_rg_calls_from "$n" | _rg_mutations)" ] || { echo "$case: Rex was changed"; _rg_down; return 1; }
    [ ! -e "$CEL_REX_STATE/regroup" ] || { echo "$case: a record was written"; _rg_down; return 1; }
    if [ "$case" = receipt ]; then rm -f "$CEL_REX_STATE/broken.json"; fi
    [ "$(_rg_snapshot)" = "$snap" ] || { echo "$case: state changed"; _rg_down; return 1; }
    _rg_down
  done
}

test_regroup_a_failed_step_after_a_window_move_is_undone_from_where_the_window_is() {
  _rg_setup
  _rg_layout
  local S_O B_7 rec out rc=0
  S_O="$(_rg_field widget-orch .rex_session)"; B_7="$(_rg_field widget-pr-7-review .rex_block)"
  printf '%s' "$(_rg_window_of_block "$B_7")" > "$FAKE_REX_DIR/fail.window-rename"
  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  [ "$rc" != 0 ] || { echo "a failed rename did not stop the run: $out"; _rg_down; return 1; }
  assert_contains "$out" "--undo" || { _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json 2>/dev/null | head -1)"
  [ -n "$rec" ] || { echo 'no record'; _rg_down; return 1; }
  # the move is recorded as made, even though the agent is not finished
  assert_eq "$(jq -r '.moves[] | select(.name == "widget-pr-7-review") | [(.moved // false), (.done // false)] | join(" ")' "$rec")" "true false" \
    || { echo 'the move was not recorded'; _rg_down; return 1; }
  rm -f "$FAKE_REX_DIR/fail.window-rename"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" || { echo "undo failed: $out"; _rg_down; return 1; }
  # undo finds the window where it really is and gives the agent a session of its own
  local sess; sess="$(_rg_session_of_block "$B_7")"
  [ -n "$sess" ] && [ "$sess" != "$S_O" ] || { echo 'pr-7 was not given a session of its own'; _rg_down; return 1; }
  assert_eq "$(_rg_session_label "$sess")" widget-pr-7-review || { _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" || { echo 'pr-7 died'; _rg_down; return 1; }
  _rg_down
}

test_regroup_plans_a_receipt_whose_session_is_gone_from_the_block_where_it_is() {
  _rg_setup
  _rg_layout
  local S_O S_7 B_7 W_7 P_7 out rc=0
  S_O="$(_rg_field widget-orch .rex_session)"; S_7="$(_rg_field widget-pr-7-review .rex_session)"
  B_7="$(_rg_field widget-pr-7-review .rex_block)"; W_7="$(_rg_window_of_block "$B_7")"; P_7="$(_rg_field widget-pr-7-review .pid)"
  # the live #577 shape: the window moved by hand, its session closed
  "$CEL_REX_BIN" window move "$W_7" -s "$S_7" --to "$S_O" >/dev/null || { _rg_down; return 1; }
  "$CEL_REX_BIN" kill "$S_7" >/dev/null || { _rg_down; return 1; }
  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "regroup refused the whole run: $out"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review '[.rex_session, .rex_scope, .pane_id, .pid] | join(" ")')" \
    "$S_O window rex/$S_O/$B_7 $P_7" || { echo 'the record did not follow the block'; _rg_down; return 1; }
  _rg_down
}

test_regroup_skips_a_receipt_whose_block_is_in_no_session_and_names_it() {
  _rg_setup
  _rg_layout
  local S_7 B_7 W_7 P_7 n out rc=0
  S_7="$(_rg_field widget-pr-7-review .rex_session)"; B_7="$(_rg_field widget-pr-7-review .rex_block)"
  W_7="$(_rg_window_of_block "$B_7")"; P_7="$(_rg_field widget-pr-7-review .pid)"
  # the window is gone from Rex but its process still runs (the block is nowhere)
  jq --arg w "$W_7" '(.sessions[].windows) |= map(select(.window_id != $w))' "$FAKE_REX_DIR/state.json" > "$FAKE_REX_DIR/s.tmp" \
    && mv "$FAKE_REX_DIR/s.tmp" "$FAKE_REX_DIR/state.json"
  n="$(_rg_ncalls)"
  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "regroup refused the whole run: $out"; _rg_down; return 1; }
  assert_contains "$out" "skipped widget-pr-7-review" || { _rg_down; return 1; }
  assert_contains "$out" "block is in no Rex session" || { _rg_down; return 1; }
  [ -z "$(_rg_calls_from "$n" | grep -- "$W_7" || true)" ] || { echo 'a Rex call named the gone window'; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review .pid)" "$P_7" || { _rg_down; return 1; }
  # the rest were regrouped
  assert_eq "$(_rg_field widget-pr-8-review .rex_scope)" window || { echo 'pr-8 was not moved'; _rg_down; return 1; }
  _rg_down
}

test_regroup_skips_an_agent_whose_window_holds_another_block_and_names_it() {
  _rg_setup
  _rg_layout
  local B_7 W_7 n out rc=0
  B_7="$(_rg_field widget-pr-7-review .rex_block)"; W_7="$(_rg_window_of_block "$B_7")"
  # the owner split a pane into pr-7's window: a window move would carry it
  jq --arg w "$W_7" '(.sessions[].windows[] | select(.window_id == $w) | .layers[0].blocks) += [{block_id:"blk:owner-pane",label:"shell"}]' \
    "$FAKE_REX_DIR/state.json" > "$FAKE_REX_DIR/s.tmp" && mv "$FAKE_REX_DIR/s.tmp" "$FAKE_REX_DIR/state.json"
  n="$(_rg_ncalls)"
  out="$( (cmd_regroup) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "regroup refused the whole run: $out"; _rg_down; return 1; }
  assert_contains "$out" "skipped widget-pr-7-review" || { _rg_down; return 1; }
  assert_contains "$out" "another block" || { _rg_down; return 1; }
  [ -z "$(_rg_calls_from "$n" | grep -- "window move $W_7" || true)" ] || { echo 'the owner pane was moved with pr-7'; _rg_down; return 1; }
  _rg_down
}

# AN ADOPTED SESSION GETS ITS OWN LABEL BACK, also when its adopter was skipped: the
# orchestrator's window holds an owner's pane, so it stays put, yet its session is still
# adopted and renamed for the product as the reviewers move in. The undo names it
# widget-orch again - the label Rex had for it - not an empty one.
test_regroup_undo_relabels_an_adopted_session_whose_adopter_was_skipped() {
  _rg_setup
  _rg_layout
  local S_O W_O rec out
  S_O="$(_rg_field widget-orch .rex_session)"; W_O="$(_rg_field widget-orch .rex_window)"
  jq --arg w "$W_O" '(.sessions[].windows[] | select(.window_id == $w) | .layers[0].blocks) += [{block_id:"blk:owner-pane",label:"shell"}]' \
    "$FAKE_REX_DIR/state.json" > "$FAKE_REX_DIR/s.tmp" && mv "$FAKE_REX_DIR/s.tmp" "$FAKE_REX_DIR/state.json"
  out="$( (cmd_regroup) 2>&1 )" || { echo "regroup failed: $out"; _rg_down; return 1; }
  assert_contains "$out" "skipped widget-orch" || { _rg_down; return 1; }
  assert_eq "$(_rg_session_label "$S_O")" widget || { _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json 2>/dev/null | head -1)"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" || { echo "undo failed: $out"; _rg_down; return 1; }
  assert_eq "$(_rg_session_label "$S_O")" widget-orch || { echo "the adopted session is labelled '$(_rg_session_label "$S_O")'"; _rg_down; return 1; }
  _rg_down
}

test_regroup_undo_refuses_a_record_outside_the_regroup_folder() {
  _rg_setup
  _rg_layout
  local rec out rc=0 snap
  ( cmd_regroup ) >/dev/null 2>&1 || { echo 'the regroup itself failed'; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json | head -1)"
  cp "$rec" "$RT/elsewhere.json"
  snap="$(_rg_snapshot)"
  out="$( (cmd_regroup --undo "$RT/elsewhere.json") 2>&1 )" || rc=$?
  [ "$rc" != 0 ] || { echo "an outside record was undone: $out"; _rg_down; return 1; }
  assert_contains "$out" "not in the regroup folder" || { _rg_down; return 1; }
  [ "$(_rg_snapshot)" = "$snap" ] || { echo 'state changed'; _rg_down; return 1; }
  _rg_down
}

test_regroup_undo_keeps_the_product_record_when_an_agent_was_skipped() {
  _rg_setup
  _rg_layout
  local rec out
  ( cmd_regroup ) >/dev/null 2>&1 || { echo 'the regroup itself failed'; _rg_down; return 1; }
  rec="$(ls "$CEL_REX_STATE"/regroup/*.json | head -1)"
  # pr-7's receipt no longer matches the record (relaunched since): undo must skip it
  jq '.pid = 999999' "$CEL_REX_STATE/widget-pr-7-review.json" > "$RT/r" && mv "$RT/r" "$CEL_REX_STATE/widget-pr-7-review.json"
  out="$( (cmd_regroup --undo "$rec") 2>&1 )" || true
  assert_contains "$out" "skipped widget-pr-7-review" || { _rg_down; return 1; }
  [ -e "$CEL_REX_STATE/product-sessions/alpha__widget.json" ] || { echo 'the product record was deleted with an agent skipped'; _rg_down; return 1; }
  _rg_down
}

test_a_moved_window_record_follows_its_window_for_restart_and_stop() {
  _rg_setup
  _rg_layout
  local f7="$CEL_REX_STATE/widget-pr-7-review.json" f8="$CEL_REX_STATE/widget-pr-8-review.json"
  local S_7 B_7 W_7 T S_8 B_8 P_7 got out
  S_7="$(_rg_field widget-pr-7-review .rex_session)"; B_7="$(_rg_field widget-pr-7-review .rex_block)"
  W_7="$(_rg_window_of_block "$B_7")"; P_7="$(_rg_field widget-pr-7-review .pid)"
  S_8="$(_rg_field widget-pr-8-review .rex_session)"; B_8="$(_rg_field widget-pr-8-review .rex_block)"
  T="$(_rg_field widget-orch .rex_session)"
  # Rex moves pr-7's window into the orchestrator's session (its id and block kept), and core
  # closes the session the window left, so the receipt names a session that is gone.
  "$CEL_REX_BIN" window move "$W_7" -s "$S_7" --to "$T" >/dev/null || { echo 'fixture: window move failed'; _rg_down; return 1; }
  "$CEL_REX_BIN" kill "$S_7" >/dev/null || { echo 'fixture: kill failed'; _rg_down; return 1; }
  _rg_has_session "$S_7" && { echo 'fixture: old session still there'; _rg_down; return 1; }

  # restart reads the receipt through the record: it names the window's new session
  got="$(_rex_prev_session "$f7" widget-pr-7-review)" || { echo 'restart could not read the moved record'; _rg_down; return 1; }
  assert_eq "$(cut -f1 <<<"$got")" "$T" || { _rg_down; return 1; }
  assert_eq "$(cut -f2 <<<"$got")" "$B_7" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review '[.rex_session, .pane_id, .rex_window] | join(" ")')" \
    "$T rex/$T/$B_7 $W_7" || { echo 'the record did not follow its window'; _rg_down; return 1; }

  # retire (stop) closes that block through the record, and the process ends
  out="$( (_rex_stop_receipt "$f7") 2>&1 )" || { echo "stop refused: $out"; _rg_down; return 1; }
  [ ! -e "$f7" ] || { echo 'the stopped receipt is still there'; _rg_down; return 1; }
  [ -z "$(_rg_session_of_block "$B_7")" ] || { echo 'the block is still in Rex'; _rg_down; return 1; }
  # the other reviewer is untouched: its window and receipt still hold
  assert_eq "$(_rg_session_of_block "$B_8")" "$S_8" || { echo 'pr-8 was moved or closed'; _rg_down; return 1; }
  _rex_live "$f8" || { echo 'pr-8 died'; _rg_down; return 1; }
  _rg_down
}

# A STEWARD TICK MAKES EVERY RECEIPT FOLLOW ITS BLOCK. A window Rex moved by
# hand keeps its block: after one tick the receipt names the session that holds
# the block (session, window and pane), and the tick moves no window itself.
test_steward_tick_makes_a_moved_window_receipt_follow_its_block() {
  _rg_setup
  _rg_layout
  local S_7 B_7 W_7 T out
  S_7="$(_rg_field widget-pr-7-review .rex_session)"; B_7="$(_rg_field widget-pr-7-review .rex_block)"
  W_7="$(_rg_window_of_block "$B_7")"; T="$(_rg_field widget-orch .rex_session)"
  "$CEL_REX_BIN" window move "$W_7" -s "$S_7" --to "$T" >/dev/null || { echo 'fixture: window move failed'; _rg_down; return 1; }
  out="$(rex_generation_tick 2>&1)" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review '[.rex_session, .rex_window, .pane_id] | join(" ")')" \
    "$T $W_7 rex/$T/$B_7" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$(_rg_session_of_block "$B_7")" "$T" || { echo 'the tick moved the window'; _rg_down; return 1; }
  _rg_down
}

# A BLOCK IN NO SESSION IS LEFT AS RECORDED AND NAMED ONCE. A window closed by
# hand leaves its receipt unchanged; the steward names it on the first tick and
# not on the ticks after.
test_steward_names_a_block_in_no_session_once_and_leaves_its_receipt() {
  _rg_setup
  _rg_layout
  local S_7 B_7 W_7 before log
  S_7="$(_rg_field widget-pr-7-review .rex_session)"; B_7="$(_rg_field widget-pr-7-review .rex_block)"
  W_7="$(_rg_window_of_block "$B_7")"; before="$(cat "$CEL_REX_STATE/widget-pr-7-review.json")"
  "$CEL_REX_BIN" block close -s "$S_7" -w "$W_7" "$B_7" >/dev/null || { echo 'fixture: block close failed'; _rg_down; return 1; }
  # the steward reads the tick's stdout as Rex's answer: the note goes to stderr only
  local err
  err="$(rex_generation_tick 2>&1 1>"$RT/out1")"
  assert_eq "$(cat "$RT/out1")" "" || { echo "the note reached the tick output: $(cat "$RT/out1")"; _rg_down; return 1; }
  assert_eq "$(grep -c 'widget-pr-7-review' <<<"$err")" 1 || { echo "$err"; _rg_down; return 1; }
  log="$( { rex_generation_tick; rex_generation_tick; } 2>&1 )"
  assert_eq "$(grep -c 'widget-pr-7-review' <<<"$log")" 0 || { echo "named again: $log"; _rg_down; return 1; }
  assert_eq "$(cat "$CEL_REX_STATE/widget-pr-7-review.json")" "$before" || { echo 'the receipt changed'; _rg_down; return 1; }
  _rg_down
}

# THE RECORD PASS GOES ON PAST A STALE RECORD. Two receipts name sessions Rex has
# closed, their terminals moved into the orchestrator's session; a third names a
# terminal in no session. Rex lists an empty session (its "windows" left out) ahead
# of the orchestrator's, and another that closes while the pass reads it. Each stale
# receipt that can be placed is placed, the one that cannot is named once, and none
# of them stops the rest.
test_steward_record_pass_places_stale_records_past_an_empty_and_a_closing_session() {
  _rg_setup
  local out E EB V S_O S_7 S_8 S_9 B_7 B_8 B_9 W_7 W_8 W_9
  out="$("$CEL_REX_BIN" new stray --cwd "$RT" --window stray -- sleep 300)" || { _rg_down; return 1; }
  E="$(jq -r .session_id <<<"$out")"; EB="$(jq -r '.initial_windows[0].block_ids[0]' <<<"$out")"
  "$CEL_REX_BIN" block close -s "$E" "$EB" >/dev/null || { echo 'fixture: block close failed'; _rg_down; return 1; }
  out="$("$CEL_REX_BIN" new vanish --cwd "$RT" --window vanish -- sleep 300)" || { _rg_down; return 1; }
  V="$(jq -r .session_id <<<"$out")"
  _rg_layout
  _rg_reviewer widget-pr-9-review 9
  S_O="$(_rg_field widget-orch .rex_session)"
  S_7="$(_rg_field widget-pr-7-review .rex_session)"; B_7="$(_rg_field widget-pr-7-review .rex_block)"
  S_8="$(_rg_field widget-pr-8-review .rex_session)"; B_8="$(_rg_field widget-pr-8-review .rex_block)"
  S_9="$(_rg_field widget-pr-9-review .rex_session)"; B_9="$(_rg_field widget-pr-9-review .rex_block)"
  W_7="$(_rg_window_of_block "$B_7")"; W_8="$(_rg_window_of_block "$B_8")"; W_9="$(_rg_window_of_block "$B_9")"
  # pr-7 and pr-9: their windows move into the orchestrator's session, and their sessions close
  "$CEL_REX_BIN" window move "$W_7" -s "$S_7" --to "$S_O" >/dev/null && "$CEL_REX_BIN" kill "$S_7" >/dev/null \
    || { echo 'fixture: moving pr-7 failed'; _rg_down; return 1; }
  "$CEL_REX_BIN" window move "$W_9" -s "$S_9" --to "$S_O" >/dev/null && "$CEL_REX_BIN" kill "$S_9" >/dev/null \
    || { echo 'fixture: moving pr-9 failed'; _rg_down; return 1; }
  # pr-8: its terminal closes, so its block is in no session
  "$CEL_REX_BIN" block close -s "$S_8" -w "$W_8" "$B_8" >/dev/null || { echo 'fixture: closing pr-8 failed'; _rg_down; return 1; }
  # Rex lists V ahead of the orchestrator's session, and V closes once the pass reads it
  rm -f "$RT/bin/rex"
  cat > "$RT/bin/rex" <<SH
#!/bin/bash
[[ " \$* " == *" session inspect $V "* ]] && "$CEL_ROOT/tests/lib/fake-rex" kill "$V" >/dev/null 2>&1
exec "$CEL_ROOT/tests/lib/fake-rex" "\$@"
SH
  chmod +x "$RT/bin/rex"
  out="$(rex_generation_tick 2>&1)" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-7-review '[.rex_session, .pane_id] | join(" ")')" "$S_O rex/$S_O/$B_7" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-9-review '[.rex_session, .pane_id] | join(" ")')" "$S_O rex/$S_O/$B_9" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-pr-8-review .rex_session)" "$S_8" || { _rg_down; return 1; }
  assert_eq "$(grep -c 'widget-pr-8-review' <<<"$out")" 1 || { echo "named: $out"; _rg_down; return 1; }
  _rg_has_session "$V" && { echo 'the closing session was never read by the pass'; _rg_down; return 1; }
  _rg_down
}

# A SESSION-SCOPED RECEIPT NAMES NO WINDOW. Its block moved by hand into another
# session: the receipt follows the session and pane, and gains no window it never
# had (a window is named only by a window-scoped receipt).
test_reconcile_follows_a_session_scoped_receipt_without_adding_a_window() {
  _rg_setup
  _rg_orch widget-orch
  _rg_reviewer widget-pr-7-review 7
  local f="$CEL_REX_STATE/widget-orch.json" S_O B_O W_O T before
  S_O="$(_rg_field widget-orch .rex_session)"; B_O="$(_rg_field widget-orch .rex_block)"
  W_O="$(_rg_window_of_block "$B_O")"; T="$(_rg_field widget-pr-7-review .rex_session)"
  jq 'del(.rex_window)' "$f" > "$RT/r.json" && mv "$RT/r.json" "$f"
  before="$(_rg_field widget-orch '.rex_window // "-"')"
  "$CEL_REX_BIN" window move "$W_O" -s "$S_O" --to "$T" >/dev/null || { echo 'fixture: window move failed'; _rg_down; return 1; }
  _rex_reconcile_receipt "$f" || { echo 'the receipt did not reconcile'; _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch .rex_session)" "$T" || { _rg_down; return 1; }
  assert_eq "$(_rg_field widget-orch '.rex_window // "-"')" "$before" || { echo 'a window was added to a session-scoped receipt'; _rg_down; return 1; }
  _rg_down
}
