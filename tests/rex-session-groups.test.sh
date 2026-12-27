# shellcheck shell=bash
# A product's team is one Rex session group: reviewers and team members open as
# windows in the product agent's own session, proven first, and retire by
# closing only their own window. Real receipts, real runtime processes and
# real /proc generations; only the Rex server is a fixture (tests/lib/fake-rex,
# sessions > windows > blocks with the real CLI's JSON shapes).
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/needs.sh"
source "$CEL_ROOT/lib/run.sh"

_sg_setup() {
  RT="$(mktemp -d)"
  export CEL_REX_STATE="$RT/state" CEL_REX_BIN="$RT/bin/rex" CEL_MANIFEST="$RT/agents.yaml" CEL_MANIFEST_CACHE="$RT/cache"
  export FAKE_REX_DIR="$RT/rex"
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
  printf '#!/bin/bash\nexec sleep 300\n' > "$RT/bin/runtime"
  cat > "$RT/bin/herdr" <<'SH'
#!/bin/bash
[ "$*" = 'agent list' ] || { echo 'unexpected Herdr action' >&2; exit 1; }
printf '{"result":{"agents":[]}}'
SH
  chmod +x "$RT/bin/runtime" "$RT/bin/herdr"
  SG_OLD_PATH="$PATH"; export PATH="$RT/bin:$PATH"
}
_sg_down() {
  local f
  for f in "$CEL_REX_STATE"/*.json; do
    [ -f "$f" ] && _rex_live "$f" || continue
    kill "$(jq -r .pid "$f")" 2>/dev/null || true
  done
  for f in $(jq -r '.pids[]?' "$FAKE_REX_DIR/state.json" 2>/dev/null); do kill "$f" 2>/dev/null || true; done
  export PATH="$SG_OLD_PATH"
  unset CEL_REX_STATE CEL_REX_BIN CEL_MANIFEST CEL_MANIFEST_CACHE FAKE_REX_DIR FAKE_REX_CHILD_PID
  rm -rf "$RT"
}

# The product agent, as cel agent start solo publishes it: a window of its
# product's session (widget unless a test names another product).
_sg_host() { # [name] [workspace] [product]
  ( env_role=solo wsdir="${2:-$WS}" _REX_PRODUCT="${3:-widget}"
    _rex_launch "${1:-widget-orch}" omp "$WS/repos/widget" widget "env CEL_ROLE=solo" ) >/dev/null
}
_sg_reviewer() { # -> launch output (stdout+stderr): a window of widget's session
  ( env_role=reviewer wsdir="$WS" repo=widget pr=7 _REX_PRODUCT=widget
    _rex_launch widget-pr-7-review omp "$WS/repos/widget" "widget PR 7" "env CEL_ROLE=reviewer" ) 2>&1
}
_sg_member() { # <alias> [team in its env] -> launch output
  ( env_role=member wsdir="$WS" _REX_PRODUCT=widget _REX_TEAM=login
    _rex_launch "$1" omp "$WS/repos/widget" "$1" \
      "env CEL_ROLE=member CEL_WORKSPACE=$WS CEL_TEAM=${2:-login} CEL_TEAM_MEMBER=$1" ) 2>&1
}
_sg_team() {
  mkdir -p "$WS/.cel/teams/login"
  jq -n '{feature:"login",product:"widget",lead:"widget-orch",state:"open",members:[]}' > "$WS/.cel/teams/login/team.json"
}
_sg_field() { jq -r "$2" "$CEL_REX_STATE/$1.json"; }
_sg_windows() { # <session> -> window labels, one per line
  jq -r --arg s "$1" '.sessions[] | select(.session_id == $s) | .windows[].label' "$FAKE_REX_DIR/state.json"
}
_sg_sessions() { jq -r '.sessions | length' "$FAKE_REX_DIR/state.json"; }

test_rex_reviewer_opens_as_a_window_in_its_product_session() {
  _sg_setup
  _sg_host
  local host out
  host="$(_sg_field widget-orch .rex_session)"
  assert_eq "$(jq -r --arg s "$host" '.sessions[] | select(.session_id == $s) | .label' "$FAKE_REX_DIR/state.json")" widget
  assert_eq "$(_sg_field widget-orch '[.rex_scope, .rex_host, .product] | @tsv')" "$(printf 'window\twidget\twidget')"
  out="$(_sg_reviewer)" || { echo "$out"; _sg_down; return 1; }
  assert_contains "$out" "Rex window: widget-pr-7-review in the widget product session $host"
  # one session, two windows named for their agents: the product agent's and the reviewer's
  assert_eq "$(_sg_sessions)" 1
  assert_eq "$(_sg_windows "$host")" "$(printf 'widget-orch\nwidget-pr-7-review')"
  assert_eq "$(_sg_field widget-pr-7-review .rex_session)" "$host"
  assert_eq "$(_sg_field widget-pr-7-review '[.rex_scope, .rex_host, .product] | @tsv')" "$(printf 'window\twidget\twidget')"
  assert_eq "$(_sg_field widget-pr-7-review .rex_window)" \
    "$(jq -r --arg s "$host" '.sessions[] | select(.session_id == $s) | .windows[1].window_id' "$FAKE_REX_DIR/state.json")"
  # created unfocused, labelled with its alias, in that exact session
  grep -qx "window new -s $host widget-pr-7-review --cwd $WS/repos/widget --shell=none --keep-open --focus=false --json -- /bin/bash .*" "$FAKE_REX_DIR/calls" \
    || { echo 'reviewer window was not created unfocused in the product session'; cat "$FAKE_REX_DIR/calls"; _sg_down; return 1; }
  # the shared roster lists both, the reviewer with its window identity
  local roster; roster="$(cel_agent_list)"
  assert_eq "$(jq -r '.result.agents | length' <<<"$roster")" 2
  assert_eq "$(jq -r '.result.agents[] | select(.name == "widget-pr-7-review") | [.pane_id, .rex_scope, .rex_host] | @tsv' <<<"$roster")" \
    "$(printf 'rex/%s/%s\twindow\twidget' "$host" "$(_sg_field widget-pr-7-review .rex_block)")"
  _sg_down
}

# A reviewer needs no live product agent: it joins the product session that
# agent left, or opens the product's session when there is none. Another
# workspace's product session already named widget makes this one alpha/widget.
test_rex_guest_joins_the_product_session_when_no_orchestrator_is_proven() {
  local case out host want
  for case in absent dead repurposed workspace; do
    _sg_setup
    case "$case" in
      absent) ;;
      dead) _sg_host; jq '.pid_start = "0"' "$CEL_REX_STATE/widget-orch.json" > "$RT/r" && mv "$RT/r" "$CEL_REX_STATE/widget-orch.json" ;;
      repurposed) _sg_host; export FAKE_REX_CHILD_PID=$$ ;;
      workspace) mkdir -p "$RT/other-ws" && printf 'name: beta\n' > "$RT/other-ws/workspace.yaml"
        _sg_host widget-orch "$RT/other-ws" ;;
    esac
    want=widget; [ "$case" != workspace ] || want=alpha/widget
    out="$(_sg_reviewer)" || { echo "$case: $out"; _sg_down; return 1; }
    host="$(_sg_field widget-pr-7-review .rex_session)"
    assert_eq "$(_sg_field widget-pr-7-review '[.rex_scope, .rex_host] | @tsv')" "$(printf 'window\t%s' "$want")" || { echo "case $case"; _sg_down; return 1; }
    assert_eq "$(jq -r --arg s "$host" '.sessions[] | select(.session_id == $s) | .label' "$FAKE_REX_DIR/state.json")" "$want" || { echo "case $case"; _sg_down; return 1; }
    if [ "$case" = workspace ]; then
      [ "$host" != "$(_sg_field widget-orch .rex_session)" ] || { echo 'the other workspace session was joined'; _sg_down; return 1; }
    fi
    grep -q 'no provable\|no live\|its own session' <<<"$out" && { echo "case $case: $out"; _sg_down; return 1; }
    _sg_down
  done
}

# A dry run shows which door a reviewer will take.
test_rex_reviewer_dry_run_names_the_product_session() {
  _sg_setup
  _sg_host
  cat >> "$CEL_MANIFEST" <<YAML
  pi:
    bin: "$RT/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    model_flag: --model
YAML
  cat >> "$WS/workspace.yaml" <<'YAML'
session_backend: rex
review: { model: sonnet }
YAML
  export CEL_REVIEWERS_STATE="$RT/reviewers.json" CEL_BUDGET_MAX_LIVE_AGENTS=99
  boxguard_admit() { return 0; }
  # a reviewer's model goes through this box's gateway: a fixture one
  export CEL_CONFIG_FILE="$RT/gateway-config" CEL_GATEWAY_STATE="$RT/gateway" CEL_GATEWAY_STUB="$RT/gateway-stub"
  printf 'gateway:\n  port: 8317\n' > "$CEL_CONFIG_FILE"
  mkdir -p "$RT/gateway/auth"; printf '{}' > "$RT/gateway/auth/claude-aaaaaa11-someone@example.invalid.json"
  cat > "$CEL_GATEWAY_STUB" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-sonnet-5-5"}]}' ;;
esac
EOS
  chmod +x "$CEL_GATEWAY_STUB"
  local out host; host="$(_sg_field widget-orch .rex_session)"
  out="$(cd "$WS" && cmd_run reviewer --repo widget --pr 7 --dry-run 2>&1)" || { echo "$out"; _sg_down; return 1; }
  assert_contains "$out" "rex window new -s $host widget-pr-7-review"
  # a Rex reviewer's launch line builds cargo outside its checkout too
  assert_contains "$out" "CARGO_TARGET_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/cel/target-review-widget"
  kill "$(_sg_field widget-orch .pid)"; sleep 0.2
  out="$(cd "$WS" && cmd_run reviewer --repo widget --pr 7 --dry-run 2>&1)" || { echo "$out"; _sg_down; return 1; }
  assert_contains "$out" "rex window new -s $host widget-pr-7-review" || { echo "$out"; _sg_down; return 1; }
  grep -q 'has no provable' <<<"$out" && { echo "$out"; _sg_down; return 1; }
  unset CEL_REVIEWERS_STATE CEL_BUDGET_MAX_LIVE_AGENTS CEL_CONFIG_FILE CEL_GATEWAY_STATE CEL_GATEWAY_STUB
  _sg_down
}

# Retiring a member closes ITS window - never the lead's session, the lead's
# window or another member's - and only after proving who it is.
test_rex_member_retire_closes_only_its_own_window() {
  _sg_setup
  _sg_host; _sg_team
  _sg_member widget-login-qa >/dev/null || { _sg_down; return 1; }
  _sg_member widget-login-design >/dev/null || { _sg_down; return 1; }
  local host qa_pid qa_win lead_pid out
  host="$(_sg_field widget-orch .rex_session)"; qa_win="$(_sg_field widget-login-qa .rex_window)"
  qa_pid="$(_sg_field widget-login-qa .pid)"; lead_pid="$(_sg_field widget-orch .pid)"
  assert_eq "$(_sg_field widget-login-qa '[.rex_scope, .rex_host, .team, .role] | @tsv')" "$(printf 'window\twidget\tlogin\tmember')"
  assert_eq "$(_sg_windows "$host")" "$(printf 'widget-orch\nwidget-login-qa\nwidget-login-design')"
  out="$(member_retire "$WS" login widget-login-qa 2>&1)" || { echo "$out"; _sg_down; return 1; }
  assert_contains "$out" 'closed widget-login-qa (its Rex window'
  assert_eq "$(grep '^window close' "$FAKE_REX_DIR/calls")" "window close -s $host $qa_win"
  grep -q '^kill ' "$FAKE_REX_DIR/calls" && { echo 'a session was killed'; _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" "$(printf 'widget-orch\nwidget-login-design')"
  [ ! -e "$CEL_REX_STATE/widget-login-qa.json" ] || { echo 'receipt kept after a proven close'; _sg_down; return 1; }
  ! kill -0 "$qa_pid" 2>/dev/null || { echo 'member runtime survived'; _sg_down; return 1; }
  kill -0 "$lead_pid" || { echo 'the lead died'; _sg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-login-design.json" || { echo 'the other member died'; _sg_down; return 1; }
  _sg_down
}

# Unprovable is protected: nothing closes.
test_rex_member_retire_protects_an_unprovable_window() {
  _sg_setup
  _sg_host; _sg_team
  local case out host w pid
  host="$(_sg_field widget-orch .rex_session)"
  for case in extended env repurposed; do
    rm -f "$CEL_REX_STATE/widget-login-qa.json"
    if [ "$case" = env ]; then _sg_member widget-login-qa other >/dev/null; else _sg_member widget-login-qa >/dev/null; fi
    w="$(_sg_field widget-login-qa .rex_window)"; pid="$(_sg_field widget-login-qa .pid)"
    case "$case" in
      # the owner split the member's window: not only the member's any more
      extended) jq --arg w "$w" '(.sessions[].windows[] | select(.window_id == $w) | .layers[0].blocks) += [{block_id:"block:owner"}]' \
                  "$FAKE_REX_DIR/state.json" > "$RT/s" && mv "$RT/s" "$FAKE_REX_DIR/state.json" ;;
      repurposed) export FAKE_REX_CHILD_PID=$$ ;;
    esac
    out="$(member_retire "$WS" login widget-login-qa 2>&1)" && { echo "$case: retired an unproven member: $out"; _sg_down; return 1; }
    assert_contains "$out" 'nothing closed' || { echo "case $case"; _sg_down; return 1; }
    kill -0 "$pid" || { echo "$case: member runtime was stopped"; _sg_down; return 1; }
    _sg_windows "$host" | grep -qx widget-login-qa || { echo "$case: window closed"; _sg_down; return 1; }
    [ -f "$CEL_REX_STATE/widget-login-qa.json" ] || { echo "$case: receipt dropped"; _sg_down; return 1; }
    grep -q '^window close\|^kill ' "$FAKE_REX_DIR/calls" && { echo "$case: closed something"; _sg_down; return 1; }
    unset FAKE_REX_CHILD_PID
    kill "$pid"; sleep 0.2
    # the extended window still holds the owner's block: never closed
    jq --arg w "$w" '(.sessions[].windows) |= map(select(.window_id != $w))' "$FAKE_REX_DIR/state.json" > "$RT/s" && mv "$RT/s" "$FAKE_REX_DIR/state.json"
  done
  _sg_down
}

# A member whose runtime exited leaves a finished window; it closes only when
# Rex shows nothing runs there, and the lead's session stays.
test_rex_member_retire_closes_an_exited_members_finished_window() {
  _sg_setup
  _sg_host; _sg_team
  _sg_member widget-login-qa >/dev/null
  local host pid out
  host="$(_sg_field widget-orch .rex_session)"; pid="$(_sg_field widget-login-qa .pid)"
  kill "$pid"; for ((i=0;i<50;i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
  out="$(member_retire "$WS" login widget-login-qa 2>&1)" || { echo "$out"; _sg_down; return 1; }
  assert_contains "$out" 'closed its finished Rex window'
  assert_eq "$(_sg_windows "$host")" widget-orch
  [ ! -e "$CEL_REX_STATE/widget-login-qa.json" ] || { echo 'receipt kept'; _sg_down; return 1; }
  _sg_down
}

# Stopping a guest (cel ws down) closes its terminal only, in its window.
test_rex_stop_closes_only_the_guest_terminal() {
  _sg_setup
  _sg_host
  _sg_reviewer >/dev/null
  local host; host="$(_sg_field widget-orch .rex_session)"
  rex_agent_stop "$(_sg_field widget-pr-7-review .pane_id)" || { _sg_down; return 1; }
  grep -q "^block close -s $host -w window:" "$FAKE_REX_DIR/calls" || { echo 'block close was not window-scoped'; _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" widget-orch
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo 'the product agent died'; _sg_down; return 1; }
  _sg_down
}

# STOPPING AN AGENT THROUGH ITS RECEIPT (cel agent stop, ws down, retirement:
# rex_agent_stop) removes the record and the agent's omp subagent overlay with it,
# and leaves another agent's overlay alone.
test_rex_stop_removes_the_stopped_agents_subagent_overlay() {
  _sg_setup
  _sg_host
  _sg_reviewer >/dev/null
  printf 'modelRoles:\n' >"$CEL_REX_STATE/widget-pr-7-review.subagents.yml" \
    && printf 'modelRoles:\n' >"$CEL_REX_STATE/widget-orch.subagents.yml" || { _sg_down; return 1; }
  rex_agent_stop "$(_sg_field widget-pr-7-review .pane_id)" || { _sg_down; return 1; }
  [ ! -e "$CEL_REX_STATE/widget-pr-7-review.json" ] || { echo 'receipt kept'; _sg_down; return 1; }
  [ ! -e "$CEL_REX_STATE/widget-pr-7-review.subagents.yml" ] || { echo "the stopped agent's overlay is left"; _sg_down; return 1; }
  [ -e "$CEL_REX_STATE/widget-orch.subagents.yml" ] || { echo "another agent's overlay went"; _sg_down; return 1; }
  _sg_down
}

# CLOSING THE LAST AGENT WINDOW OF A PRODUCT SESSION closes that session and its
# record, and nothing else. A session still holding a window that is no agent's
# (the owner moved one in) stays, record and all; another product's session is
# never touched. The product session is named for the product, as a launch
# records it.
test_rex_closing_the_last_agent_window_closes_the_empty_product_session_only() {
  local case S G owner_json ows oww
  for case in empty owner; do
    _sg_setup
    _sg_host; _sg_reviewer >/dev/null || { _sg_down; return 1; }
    printf 'modelRoles:\n' >"$CEL_REX_STATE/widget-pr-7-review.subagents.yml" || { _sg_down; return 1; }
    S="$(_sg_field widget-orch .rex_session)"
    "$CEL_REX_BIN" session rename "$S" widget >/dev/null
    rex_product_session_write alpha widget "$S" widget adopted
    _sg_host gadget-orch "$WS" gadget
    G="$(_sg_field gadget-orch .rex_session)"
    rex_product_session_write alpha gadget "$G" gadget adopted
    # the product agent stops: its window goes, the reviewer's window stays
    rex_agent_stop "$(_sg_field widget-orch .pane_id)" || { echo "$case: the orchestrator did not stop"; _sg_down; return 1; }
    [ "$(rex_product_session_ids | grep -cx "$S")" = 1 ] || { echo "$case: its record went with the orchestrator's window"; _sg_down; return 1; }
    if [ "$case" = owner ]; then
      owner_json="$("$CEL_REX_BIN" new owner-shell --cwd "$RT" --window owner -- sleep 300)"
      ows="$(jq -r .session_id <<<"$owner_json")"; oww="$(jq -r '.initial_windows[0].window_id' <<<"$owner_json")"
      "$CEL_REX_BIN" window move "$oww" -s "$ows" --to "$S" >/dev/null || { _sg_down; return 1; }
    fi
    rex_agent_close "$CEL_REX_STATE/widget-pr-7-review.json" || { echo "$case: the reviewer's window was not closed"; _sg_down; return 1; }
    [ ! -e "$CEL_REX_STATE/widget-pr-7-review.subagents.yml" ] || { echo "$case: the reviewer's overlay is left after its window closed"; _sg_down; return 1; }
    if [ "$case" = owner ]; then
      assert_eq "$(_sg_windows "$S")" owner || { _sg_down; return 1; }
      [ "$(rex_product_session_ids | grep -cx "$S")" = 1 ] || { echo 'the record of a session holding the owner window went'; _sg_down; return 1; }
      ! grep -qx "kill $S" "$FAKE_REX_DIR/calls" || { echo 'a session holding the owner window was killed'; _sg_down; return 1; }
    else
      jq -e --arg s "$S" 'any(.sessions[]; .session_id == $s)' "$FAKE_REX_DIR/state.json" >/dev/null \
        && { echo 'the empty product session was not closed'; _sg_down; return 1; }
      grep -qx "kill $S" "$FAKE_REX_DIR/calls" || { echo 'the empty product session was not killed'; _sg_down; return 1; }
      assert_eq "$(rex_product_session_ids)" "$G" || { _sg_down; return 1; }
    fi
    jq -e --arg s "$G" 'any(.sessions[]; .session_id == $s)' "$FAKE_REX_DIR/state.json" >/dev/null \
      || { echo "$case: another product's session was closed"; _sg_down; return 1; }
    ! grep -qx "kill $G" "$FAKE_REX_DIR/calls" || { echo "$case: another product's session was killed"; _sg_down; return 1; }
    _sg_down
  done
}

# A PASS READS A BUSY SESSION ONCE (b281): the receipt check inspects the session of each live agent's terminal, and
# the sweep takes that reading for a session a live agent is in - not idle either way - instead of inspecting it again.
# A session with no agent is still judged by the sweep (inspected, and kept: its terminal has no receipt), and nothing
# is closed.
test_rex_pass_inspects_a_busy_product_session_once_and_still_judges_an_idle_one() {
  _sg_setup
  _sg_host
  _sg_host gadget-orch "$WS" gadget
  local S G I idle_json
  S="$(_sg_field widget-orch .rex_session)"
  G="$(_sg_field gadget-orch .rex_session)"
  rex_product_session_write alpha widget "$S" widget adopted
  rex_product_session_write alpha gadget "$G" gadget adopted
  idle_json="$("$CEL_REX_BIN" new idle-shell --cwd "$RT" -- sleep 300)" || { _sg_down; return 1; }
  I="$(jq -r .session_id <<<"$idle_json")"
  rex_product_session_write alpha idle "$I" idle adopted
  local -A seen=()
  : > "$FAKE_REX_DIR/calls"
  _rex_follow_receipts seen || { echo "the receipt check failed"; _sg_down; return 1; }
  _rex_sweep_sessions seen || { echo "the sweep failed"; _sg_down; return 1; }
  assert_eq "$(grep -cx "session inspect $S --json" "$FAKE_REX_DIR/calls")" 1 || { cat "$FAKE_REX_DIR/calls"; _sg_down; return 1; }
  assert_eq "$(grep -cx "session inspect $G --json" "$FAKE_REX_DIR/calls")" 1 || { cat "$FAKE_REX_DIR/calls"; _sg_down; return 1; }
  assert_eq "$(grep -cx "session inspect $I --json" "$FAKE_REX_DIR/calls")" 1 || { cat "$FAKE_REX_DIR/calls"; _sg_down; return 1; }
  ! grep -q '^kill ' "$FAKE_REX_DIR/calls" || { echo "a session was closed"; _sg_down; return 1; }
  _sg_down
}

# After a Rex server restart the product agent comes back in a new session
# (its recorded line); a reviewer or member never resumes from its receipt,
# and its door - cel agent start reviewer, cel team add - opens it as a window in the
# product agent's NEW session, not the dead one.
test_rex_guest_relaunch_after_restart_opens_in_the_resumed_product_session() {
  _sg_setup
  _sg_host; _sg_reviewer >/dev/null
  local old new
  old="$(_sg_field widget-orch .rex_session)"
  assert_contains "$(_rex_resume_veto "$CEL_REX_STATE/widget-pr-7-review.json")" 'reviewers never resume'
  # the server goes away: every runtime with it, and the new server's
  # restored sessions are shells (here: none at all)
  kill "$(_sg_field widget-orch .pid)" "$(_sg_field widget-pr-7-review .pid)"; sleep 0.2
  printf '{"sessions":[],"pids":{},"n":100}' > "$FAKE_REX_DIR/state.json"
  _sg_host
  new="$(_sg_field widget-orch .rex_session)"
  [ "$new" != "$old" ] || { echo 'fixture did not move the product agent'; _sg_down; return 1; }
  _sg_reviewer >/dev/null || { _sg_down; return 1; }
  assert_eq "$(_sg_field widget-pr-7-review '[.rex_scope, .rex_session] | @tsv')" "$(printf 'window\t%s' "$new")"
  assert_eq "$(_sg_windows "$new")" "$(printf 'widget-orch\nwidget-pr-7-review')"
  # a member's receipt says how it comes back
  jq -n '{name:"widget-login-qa",role:"member",team:"login",pid:2,pid_start:"x"}' > "$RT/m.json"
  assert_contains "$(_rex_resume_veto "$RT/m.json")" 'team members never resume - its lead retires and adds it again: cel team retire login widget-login-qa'
  _sg_down
}

# A window-scoped receipt must name its window and host; the roster fails
# closed on one that does not.
test_rex_roster_refuses_an_incomplete_window_receipt() {
  _sg_setup
  _sg_host; _sg_reviewer >/dev/null
  cel_agent_list >/dev/null || { _sg_down; return 1; }
  local f="$CEL_REX_STATE/widget-pr-7-review.json"
  jq 'del(.rex_window)' "$f" > "$RT/r" && cp "$RT/r" "$f"
  if rex_agent_list >/dev/null 2>&1; then echo 'window receipt without its window was listed'; _sg_down; return 1; fi
  jq '.rex_scope = "pane"' "$CEL_REX_STATE/widget-orch.json" > "$RT/r" && cp "$RT/r" "$CEL_REX_STATE/widget-orch.json"
  jq '.rex_window = "w"' "$f" > "$RT/r" && cp "$RT/r" "$f"
  if rex_agent_list >/dev/null 2>&1; then echo 'unknown scope was listed'; _sg_down; return 1; fi
  _sg_down
}

# Receipts written before scopes existed - every live product agent and
# reviewer at upgrade - carry no rex_scope or rex_window. They are session
# scoped: listed as such, and their product's session still takes a reviewer.
test_rex_pre_scope_receipt_lists_as_session_scope_and_its_product_takes_a_reviewer() {
  _sg_setup
  _sg_host
  local f="$CEL_REX_STATE/widget-orch.json" host
  jq 'del(.rex_scope, .rex_window)' "$f" > "$RT/r" && cp "$RT/r" "$f"
  host="$(_sg_field widget-orch .rex_session)"
  assert_eq "$(rex_agent_list | jq -r '.result.agents[] | select(.name == "widget-orch") | (.rex_scope // "absent")')" absent
  _sg_reviewer >/dev/null || { _sg_down; return 1; }
  assert_eq "$(_sg_field widget-pr-7-review '[.rex_scope, .rex_session] | @tsv')" "$(printf 'window\t%s' "$host")"
  assert_eq "$(rex_agent_list | jq '.result.agents | length')" 2
  _sg_down
}

# A REVIEWER OR MEMBER STARTS CLEAN UNDER REX TOO. Its private launch script
# exports the workspace's env and env.local before the shared launch line, so
# the line's scrub is what keeps those owner secrets - and the caller's - out
# of the runtime, while the gateway key the line sets survives. A product
# agent is unchanged: it still inherits them (docs/architecture.md). Values
# are fixtures; the runtime records only the named variables.
test_rex_helper_runtime_gets_no_workspace_or_caller_secrets() {
  _sg_setup
  printf 'export CLOUDFLARE_API_TOKEN=fixture-cloudflare\nDEPLOY_SECRET=fixture-deploy\n' > "$WS/env.local"
  cat > "$RT/bin/runtime" <<EOF
#!/bin/bash
for n in CLOUDFLARE_API_TOKEN DEPLOY_SECRET FOO_TOKEN OMP_GATEWAY_TOKEN CEL_SESSION_ID; do printf '%s=%s;' "\$n" "\${!n-<unset>}"; done > "$RT/env-\$CEL_ROLE.tmp"
mv "$RT/env-\$CEL_ROLE.tmp" "$RT/env-\$CEL_ROLE"
exec sleep 300
EOF
  local role prefix i want
  for role in reviewer member solo; do
    prefix="$(GATEWAY_ENV=("OMP_GATEWAY_TOKEN=fixture-gateway" "CEL_SESSION_ID=widget-$role"); _run_launch_env "$role" "$WS" "" "" omp)"
    ( export FOO_TOKEN=fixture-foo; env_role="$role" wsdir="$WS"
      _rex_launch "widget-$role" omp "$WS/repos/widget" "widget $role" "$prefix" ) >/dev/null 2>&1 \
      || { echo "the Rex launch of $role failed"; _sg_down; return 1; }
    for ((i=0;i<50;i++)); do [ -f "$RT/env-$role" ] && break; sleep 0.1; done
    if [ "$role" = solo ]; then
      want="CLOUDFLARE_API_TOKEN=fixture-cloudflare;DEPLOY_SECRET=fixture-deploy;FOO_TOKEN=fixture-foo;"
    else
      want="CLOUDFLARE_API_TOKEN=<unset>;DEPLOY_SECRET=<unset>;FOO_TOKEN=<unset>;"
    fi
    want+="OMP_GATEWAY_TOKEN=fixture-gateway;CEL_SESSION_ID=widget-$role;"
    assert_eq "$(cat "$RT/env-$role" 2>/dev/null)" "$want" || { echo "role $role"; _sg_down; return 1; }
  done
  _sg_down
}

# THE PRODUCT SESSION. Every product agent - orchestrator, lead, lane, PR
# reviewer, team member - opens as a window named for the agent, in one Rex
# session named for the product; core keeps a session of its own.
test_rex_product_agents_open_as_windows_in_one_session_named_for_the_product() {
  _sg_setup
  _sg_host
  _sg_host widget-lead "$WS" widget
  _sg_host widget-disk "$WS" widget
  _sg_team
  _sg_reviewer >/dev/null || { _sg_down; return 1; }
  _sg_member widget-login-qa >/dev/null || { _sg_down; return 1; }
  local host a
  host="$(_sg_field widget-orch .rex_session)"
  assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  assert_eq "$(jq -r --arg s "$host" '.sessions[] | select(.session_id == $s) | .label' "$FAKE_REX_DIR/state.json")" widget || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" "$(printf 'widget-orch\nwidget-lead\nwidget-disk\nwidget-pr-7-review\nwidget-login-qa')" || { _sg_down; return 1; }
  for a in widget-orch widget-lead widget-disk widget-pr-7-review widget-login-qa; do
    assert_eq "$(_sg_field "$a" '[.rex_session, .rex_scope, .rex_host, .product] | @tsv')" "$(printf '%s\twindow\twidget\twidget' "$host")" \
      || { echo "$a"; _sg_down; return 1; }
  done
  _sg_down
}

test_rex_core_keeps_a_session_of_its_own() {
  _sg_setup
  _sg_host
  ( env_role=core wsdir="$WS" _rex_launch core omp "$WS/repos/widget" "celestial/core" "env CEL_ROLE=core" ) >/dev/null 2>&1 \
    || { echo 'core did not launch'; _sg_down; return 1; }
  local host core_s
  host="$(_sg_field widget-orch .rex_session)"; core_s="$(_sg_field core .rex_session)"
  [ "$core_s" != "$host" ] || { echo 'core shares the product session'; _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 2 || { _sg_down; return 1; }
  assert_eq "$(jq -r --arg s "$core_s" '.sessions[] | select(.session_id == $s) | .label' "$FAKE_REX_DIR/state.json")" core || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$core_s")" "celestial/core" || { _sg_down; return 1; }
  assert_eq "$(_sg_field core '[.rex_scope, (.rex_host // "-"), (.product // "-")] | @tsv')" "$(printf 'session\t-\t-')" || { _sg_down; return 1; }
  [ -z "$(rex_product_session_ids | grep -x "$core_s")" ] || { echo 'a product session records core'; _sg_down; return 1; }
  _sg_down
}

# Windows alone cannot tell us whether the restart left a second terminal.
test_rex_solo_restart_keeps_exactly_the_live_blocks_in_one_product_session() {
  _sg_setup
  _sg_host
  _sg_host widget-rex
  local host old peer
  host="$(_sg_field widget-orch .rex_session)"
  old="$(_sg_field widget-orch .pane_id)"
  peer="$(_sg_field widget-rex .rex_block)"
  _REX_REPLACE="$old" _sg_host || { _sg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" && _rex_live "$CEL_REX_STATE/widget-rex.json" &&
    jq -e --arg host "$host" --arg old "${old##*/}" --arg peer "$peer" --arg new "$(_sg_field widget-orch .rex_block)" '
      $new != $old and (.sessions | length == 1) and (.sessions[0] |
        .session_id == $host and (.windows | length == 2) and
        ([.windows[].layers[].blocks[].block_id] | sort) == ([$new,$peer] | sort))' \
      "$FAKE_REX_DIR/state.json" >/dev/null || { jq . "$FAKE_REX_DIR/state.json"; _sg_down; return 1; }
  _sg_down
}

# a2: restarting one product agent in place, and retiring another, touch only
# their own windows: the others keep their processes, their windows and the session.
test_rex_restart_and_retire_of_one_product_agent_leave_the_others_running() {
  _sg_setup
  _sg_host
  _sg_host widget-lead "$WS" widget
  _sg_reviewer >/dev/null || { _sg_down; return 1; }
  local host orch_pid lead_pid rev_old rev_pane
  host="$(_sg_field widget-orch .rex_session)"
  orch_pid="$(_sg_field widget-orch .pid)"; lead_pid="$(_sg_field widget-lead .pid)"
  rev_old="$(_sg_field widget-pr-7-review .pid)"; rev_pane="$(_sg_field widget-pr-7-review .pane_id)"
  ( env_role=reviewer wsdir="$WS" repo=widget pr=7 _REX_PRODUCT=widget _REX_REPLACE="$rev_pane" \
      _rex_launch widget-pr-7-review omp "$WS/repos/widget" "widget PR 7" "env CEL_ROLE=reviewer" ) >/dev/null 2>&1 \
    || { echo 'the reviewer did not restart'; _sg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" || { echo 'the reviewer is not live'; _sg_down; return 1; }
  kill -0 "$rev_old" 2>/dev/null && { echo 'the reviewer kept its old runtime'; _sg_down; return 1; }
  kill -0 "$orch_pid" && kill -0 "$lead_pid" || { echo 'restarting one agent stopped another'; _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" "$(printf 'widget-orch\nwidget-lead\nwidget-pr-7-review')" || { _sg_down; return 1; }
  rex_agent_close "$CEL_REX_STATE/widget-lead.json" || { echo 'the lead was not retired'; _sg_down; return 1; }
  kill -0 "$lead_pid" 2>/dev/null && { echo 'the retired lead still runs'; _sg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" && _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" \
    || { echo 'retiring the lead ended another agent'; _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" "$(printf 'widget-orch\nwidget-pr-7-review')" || { _sg_down; return 1; }
  _sg_down
}

# a3: retiring a reviewer closes its window and no more; the product session goes
# with its last agent, and its record with it.
test_rex_retiring_a_reviewer_closes_its_window_and_the_session_goes_with_the_last_agent() {
  _sg_setup
  _sg_host
  _sg_reviewer >/dev/null || { _sg_down; return 1; }
  local host
  host="$(_sg_field widget-orch .rex_session)"
  assert_eq "$(_sg_windows "$host")" "$(printf 'widget-orch\nwidget-pr-7-review')" || { _sg_down; return 1; }
  rex_agent_close "$CEL_REX_STATE/widget-pr-7-review.json" || { echo 'the reviewer was not retired'; _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" widget-orch || { _sg_down; return 1; }
  [ "$(rex_product_session_ids | grep -cx "$host")" = 1 ] || { echo 'the product session went with a reviewer'; _sg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo 'the orchestrator died with the reviewer'; _sg_down; return 1; }
  rex_agent_close "$CEL_REX_STATE/widget-orch.json" || { echo 'the orchestrator was not retired'; _sg_down; return 1; }
  jq -e --arg s "$host" 'any(.sessions[]; .session_id == $s)' "$FAKE_REX_DIR/state.json" >/dev/null \
    && { echo 'the product session outlived its last agent'; _sg_down; return 1; }
  [ -z "$(rex_product_session_ids)" ] || { echo 'its record outlived it'; _sg_down; return 1; }
  _sg_down
}

# Two first launches of one product, while another process holds the product's
# record lock, open nothing until it is released; then they share one session.
test_rex_two_first_launches_of_a_product_share_one_session() {
  _sg_setup
  local lock="$CEL_REX_STATE/product-sessions/alpha__widget.lock" held="$RT/held" i host
  mkdir -p "$(dirname "$lock")"
  ( exec {h}>"$lock"; flock "$h"; : > "$held"; sleep 1.5 ) &
  for ((i = 0; i < 100; i++)); do [ -e "$held" ] && break; sleep 0.05; done
  [ -e "$held" ] || { echo 'the lock holder did not start'; wait; _sg_down; return 1; }
  ( _sg_host widget-orch ) &
  ( _sg_host widget-lead "$WS" widget ) &
  sleep 0.5
  [ ! -e "$FAKE_REX_DIR/calls" ] || { echo 'a launch reached Rex while the product lock was held'; cat "$FAKE_REX_DIR/calls"; wait; _sg_down; return 1; }
  wait || true
  assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  host="$(_sg_field widget-orch .rex_session)"
  assert_eq "$(_sg_field widget-lead .rex_session)" "$host" || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host" | sort)" "$(printf 'widget-lead\nwidget-orch')" || { _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids | wc -l | tr -d ' ')" 1 || { _sg_down; return 1; }
  _sg_down
}

# A same-label session that no record names is the owner's: the product opens a
# session of its own, records it, and leaves the owner's session as it was.
test_rex_never_joins_a_same_label_session_it_did_not_record() {
  _sg_setup
  local owner_json owner_s host
  owner_json="$("$CEL_REX_BIN" new widget --cwd "$RT" --window owner -- sleep 300)" || { _sg_down; return 1; }
  owner_s="$(jq -r .session_id <<<"$owner_json")"
  _sg_host
  host="$(_sg_field widget-orch .rex_session)"
  [ "$host" != "$owner_s" ] || { echo 'joined the unrecorded session'; _sg_down; return 1; }
  assert_eq "$(_sg_windows "$owner_s")" owner || { _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "$host" || { _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 2 || { _sg_down; return 1; }
  _sg_down
}

# Rex that does not say whether the recorded session is there gets no second
# session: the launch is refused before anything opens, leaves no marker that
# would refuse a retry, and the retry once Rex answers joins the product session.
test_rex_product_launch_refused_while_rex_is_silent_opens_nothing_and_can_be_retried() {
  _sg_setup
  local host out rc=0
  _sg_host
  host="$(_sg_field widget-orch .rex_session)"
  rm -f "$RT/bin/rex"
  cat > "$RT/bin/rex" <<SH
#!/bin/bash
[ -e "$RT/rex-silent" ] && [ "\$1" = ls ] && exit 1
exec "$CEL_ROOT/tests/lib/fake-rex" "\$@"
SH
  chmod +x "$RT/bin/rex"
  : > "$RT/rex-silent"
  out="$( ( env_role=solo wsdir="$WS" _REX_PRODUCT=widget _rex_launch widget-lead omp "$WS/repos/widget" widget "env CEL_ROLE=solo" ) 2>&1)" && rc=0 || rc=$?
  [ "$rc" != 0 ] || { echo 'launched while Rex was silent'; _sg_down; return 1; }
  assert_contains "$out" 'Nothing was opened' || { _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" widget-orch || { _sg_down; return 1; }
  assert_eq "$(ls "$CEL_REX_STATE" | grep -cE '^widget-lead\.json(\.(pending|pid|replacing))?$')" 0 || { ls "$CEL_REX_STATE"; _sg_down; return 1; }
  rm -f "$RT/rex-silent"
  _sg_host widget-lead || { echo 'the retry once Rex answered was refused'; _sg_down; return 1; }
  assert_eq "$(_sg_field widget-lead .rex_session)" "$host" || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host" | sort)" "$(printf 'widget-lead\nwidget-orch')" || { _sg_down; return 1; }
  _sg_down
}

# A reviewer does not need its product agent alive: the product session the
# agent left is still the reviewer's door.
test_rex_reviewer_joins_the_product_session_with_no_live_orchestrator() {
  _sg_setup
  _sg_host
  local host orch_pid i
  host="$(_sg_field widget-orch .rex_session)"; orch_pid="$(_sg_field widget-orch .pid)"
  kill "$orch_pid"
  for ((i = 0; i < 50; i++)); do kill -0 "$orch_pid" 2>/dev/null || break; sleep 0.05; done
  _rex_live "$CEL_REX_STATE/widget-orch.json" && { echo 'the orchestrator did not die'; _sg_down; return 1; }
  _sg_reviewer >/dev/null || { _sg_down; return 1; }
  assert_eq "$(_sg_field widget-pr-7-review .rex_session)" "$host" || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" "$(printf 'widget-orch\nwidget-pr-7-review')" || { _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  _sg_down
}

# A PRODUCT AGENT JOINS ITS ORCHESTRATOR'S SESSION WHEN NO RECORD NAMES ONE. The
# orchestrator sits in the session cel made for it before product sessions, named
# <product>-orch, its window labelled for its pane. A lead or a reviewer for the
# product, with no product record, opens its window in that session, named for the
# agent, and opens no session of its own. Another product's <name>-orch session is
# not joined.
test_rex_product_agent_joins_the_orchestrators_session_named_for_the_agent() {
  local who agent S
  for who in lead reviewer; do
    _sg_setup
    ( env_role=solo wsdir="$WS" _rex_launch widget-orch omp "$WS/repos/widget" "widget solo" "env CEL_ROLE=solo" ) >/dev/null 2>&1 \
      || { echo "$who: fixture: the orchestrator did not start"; _sg_down; return 1; }
    ( env_role=solo wsdir="$WS" _rex_launch gadget-orch omp "$WS/repos/widget" "gadget solo" "env CEL_ROLE=solo" ) >/dev/null 2>&1 \
      || { echo "$who: fixture: another product's orchestrator did not start"; _sg_down; return 1; }
    S="$(_sg_field widget-orch .rex_session)"
    if [ "$who" = lead ]; then
      agent=widget-lead
      ( env_role=lead wsdir="$WS" _REX_PRODUCT=widget _rex_launch widget-lead omp "$WS/repos/widget" widget "env CEL_ROLE=lead" ) >/dev/null 2>&1 \
        || { echo 'the lead was refused'; _sg_down; return 1; }
    else
      agent=widget-pr-7-review
      _sg_reviewer >/dev/null || { echo 'the reviewer was refused'; _sg_down; return 1; }
    fi
    assert_eq "$(_sg_field "$agent" .rex_session)" "$S" || { echo "$who joined another session"; _sg_down; return 1; }
    assert_eq "$(_sg_field "$agent" '[.rex_scope, .rex_host, .product] | @tsv')" "$(printf 'window\twidget-orch\twidget')" \
      || { echo "$who: $(_sg_field "$agent" '[.rex_scope, .rex_host, .product] | @tsv')"; _sg_down; return 1; }
    assert_eq "$(_sg_windows "$S" | sort)" "$(printf 'widget solo\n%s\n' "$agent" | sort)" \
      || { echo "$who: windows $(_sg_windows "$S" | tr '\n' ' ')"; _sg_down; return 1; }
    assert_eq "$(_sg_sessions)" 2 || { echo "$who opened a session of its own"; _sg_down; return 1; }
    _sg_down
  done
}

# WITH NO RECORD, A PRODUCT AGENT IS REFUSED WHILE REX DOES NOT SAY WHETHER ITS
# ORCHESTRATOR'S SESSION IS THERE: nothing opens, and the retry once Rex answers
# joins that session.
test_rex_product_agent_without_a_record_is_refused_while_rex_is_silent() {
  _sg_setup
  local S out rc=0
  ( env_role=solo wsdir="$WS" _rex_launch widget-orch omp "$WS/repos/widget" "widget solo" "env CEL_ROLE=solo" ) >/dev/null 2>&1 \
    || { _sg_down; return 1; }
  S="$(_sg_field widget-orch .rex_session)"
  rm -f "$RT/bin/rex"
  cat > "$RT/bin/rex" <<SH
#!/bin/bash
[ -e "$RT/rex-silent" ] && [ "\$1" = ls ] && exit 1
exec "$CEL_ROOT/tests/lib/fake-rex" "\$@"
SH
  chmod +x "$RT/bin/rex"
  : > "$RT/rex-silent"
  out="$( ( env_role=lead wsdir="$WS" _REX_PRODUCT=widget _rex_launch widget-lead omp "$WS/repos/widget" widget "env CEL_ROLE=lead" ) 2>&1 )" && rc=0 || rc=$?
  [ "$rc" != 0 ] || { echo 'launched while Rex was silent'; _sg_down; return 1; }
  assert_contains "$out" 'Nothing was opened' || { _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 1 || { echo 'a session was opened while Rex was silent'; _sg_down; return 1; }
  rm -f "$RT/rex-silent"
  ( env_role=lead wsdir="$WS" _REX_PRODUCT=widget _rex_launch widget-lead omp "$WS/repos/widget" widget "env CEL_ROLE=lead" ) >/dev/null 2>&1 \
    || { echo 'the retry once Rex answered was refused'; _sg_down; return 1; }
  assert_eq "$(_sg_field widget-lead .rex_session)" "$S" || { _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  _sg_down
}

# An agent still in a session of its own (a receipt from before product
# sessions) keeps it: a restart whose terminal is still there splits beside that
# terminal in its own session, and no product session is recorded for it.
test_rex_restart_of_an_agent_still_in_its_own_session_restarts_in_that_session() {
  _sg_setup
  ( env_role=solo wsdir="$WS" _rex_launch widget-orch omp "$WS/repos/widget" widget "env CEL_ROLE=solo" ) >/dev/null 2>&1 \
    || { _sg_down; return 1; }
  local own old_pid pane out
  own="$(_sg_field widget-orch .rex_session)"; old_pid="$(_sg_field widget-orch .pid)"; pane="$(_sg_field widget-orch .pane_id)"
  assert_eq "$(_sg_field widget-orch '.rex_scope // "session"')" session || { _sg_down; return 1; }
  out="$( (env_role=solo wsdir="$WS" _REX_PRODUCT=widget _REX_REPLACE="$pane" \
      _rex_launch widget-orch omp "$WS/repos/widget" widget "env CEL_ROLE=solo") 2>&1 )" \
    || { echo "$out"; _sg_down; return 1; }
  assert_contains "$out" "In place: back in window" || { echo "$out"; _sg_down; return 1; }
  assert_eq "$(_sg_field widget-orch '[.rex_session, .rex_scope] | @tsv')" "$(printf '%s\tsession' "$own")" || { _sg_down; return 1; }
  kill -0 "$old_pid" 2>/dev/null && { echo 'the old runtime survived its restart'; _sg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo 'widget-orch is not live after its restart'; _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  [ -z "$(rex_product_session_ids)" ] || { echo 'a product session was recorded for an agent in its own session'; _sg_down; return 1; }
  _sg_down
}

# A relaunch whose previous terminal is gone opens in its product's session. For an
# orchestrator that session is the one it had, named for it, and the relaunch joins it.
test_rex_relaunch_with_no_live_terminal_opens_in_the_product_session() {
  _sg_setup
  ( env_role=solo wsdir="$WS" _rex_launch widget-orch omp "$WS/repos/widget" widget "env CEL_ROLE=solo" ) >/dev/null 2>&1 \
    || { _sg_down; return 1; }
  local own old_block out host
  own="$(_sg_field widget-orch .rex_session)"; old_block="$(_sg_field widget-orch .rex_block)"
  "$CEL_REX_BIN" block close -s "$own" "$old_block" >/dev/null || { echo 'its terminal did not close'; _sg_down; return 1; }
  out="$( (env_role=solo wsdir="$WS" _REX_PRODUCT=widget \
      _rex_launch widget-orch omp "$WS/repos/widget" widget "env CEL_ROLE=solo") 2>&1 )" \
    || { echo "$out"; _sg_down; return 1; }
  host="$(_sg_field widget-orch .rex_session)"
  [ "$host" = "$own" ] || { echo 'it did not join the orchestrator session it had'; _sg_down; return 1; }
  assert_eq "$(_sg_field widget-orch '[.rex_scope, .product] | @tsv')" "$(printf 'window\twidget')" || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" widget-orch || { _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 1 || { echo 'a second session was opened'; _sg_down; return 1; }
  _sg_down
}

test_steward_names_stale_pending_once_and_sweeps_when_cleared() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local marker="$CEL_REX_STATE/widget-lead.json.pending" note
  "$CEL_REX_BIN" block close -s "$(_sg_field widget-orch .rex_session)" -w "$(_sg_field widget-orch .rex_window)" "$(_sg_field widget-orch .rex_block)" >/dev/null || { _sg_down; return 1; }
  printf 'script\n%s\n' "$WS" > "$marker"
  rex_generation_tick >/dev/null 2>&1
  assert_eq "$(rex_sweep_notice_tick)" '' || { _sg_down; return 1; }
  touch -d '61 minutes ago' "$marker"
  note="$(rex_sweep_notice_tick)"
  [[ "$note" == *"remove $marker"*'launch widget-lead again'* ]] || { echo "missing stale launch warning: $note"; _sg_down; return 1; }
  local pending stamp
  IFS=$'\t' read -r _ _ pending stamp _ <<<"$note"
  rex_sweep_notice_sent "$pending" "$stamp" || { _sg_down; return 1; }
  assert_eq "$(rex_sweep_notice_tick)" '' && assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  [[ "$note" == *'holds the sweep and the next launch of widget-lead'*'empty sessions'* ]] || { echo "$note"; _sg_down; return 1; }
  rm "$marker"
  rex_generation_tick >/dev/null 2>&1
  assert_eq "$(_sg_sessions)" 0 || { _sg_down; return 1; }
  rex_sweep_notice_tick >/dev/null
  [ ! -e "$marker.warned" ] || { echo 'warned marker survived'; _sg_down; return 1; }
  printf 'script\n%s\n' "$WS" > "$marker"
  touch -d '61 minutes ago' "$marker"
  rex_sweep_notice_sent "$pending" "$stamp" || { _sg_down; return 1; }
  [ ! -e "$marker.warned" ] || { echo 'old acknowledgement stamped a new launch'; _sg_down; return 1; }
  note="$(rex_sweep_notice_tick)"
  [[ "$note" == *'holds the sweep and the next launch of widget-lead'* && "$note" != *'empty sessions'* ]] || { echo "$note"; _sg_down; return 1; }
  _sg_down
}

# THE STEWARD CLOSES A SESSION NO AGENT IS IN. A product session whose agent's
# terminal has gone holds no window: the tick closes it and settles the product
# record that named it.
test_steward_tick_closes_an_empty_product_session_and_settles_its_record() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S B W
  S="$(_sg_field widget-orch .rex_session)"; B="$(_sg_field widget-orch .rex_block)"; W="$(_sg_field widget-orch .rex_window)"
  "$CEL_REX_BIN" block close -s "$S" -w "$W" "$B" >/dev/null || { echo 'fixture: block close failed'; _sg_down; return 1; }
  rex_generation_tick >/dev/null 2>&1
  [ -z "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'the empty session was kept'; _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "" || { echo 'the product record was kept'; _sg_down; return 1; }
  _sg_down
}

# A DEAD AGENT'S RESTORED SHELL IS NOT AN AGENT. Its process ended, and a Rex
# restart left an idle login shell in its terminal: the session holds nothing
# else, so the tick closes it.
test_steward_tick_closes_a_session_holding_only_a_dead_agents_restored_shell() {
  needs_proc_children || return 0
  _sg_setup
  export CEL_REX_LOGIN_SHELL=zsh
  _sg_host || { _sg_down; return 1; }
  local S pid
  S="$(_sg_field widget-orch .rex_session)"; pid="$(_sg_field widget-orch .pid)"
  rex_generation_tick >/dev/null 2>&1
  "$CEL_REX_BIN" restart >/dev/null || { echo 'fixture: restart failed'; _sg_down; return 1; }
  for _ in $(seq 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
  kill -0 "$pid" 2>/dev/null && { echo 'fixture: the agent is still running'; _sg_down; return 1; }
  rex_generation_tick >/dev/null 2>&1
  [ -z "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'the session holding a dead agent shell was kept'; _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "" || { _sg_down; return 1; }
  _sg_down
}

# AN OWNER'S WINDOW IS KEPT. A session left holding only the owner's own window
# (the agent's window closed) is not closed; its product record stays, so the
# product's next agent rejoins it.
test_steward_tick_keeps_a_session_holding_only_an_owners_window() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S B W
  S="$(_sg_field widget-orch .rex_session)"; B="$(_sg_field widget-orch .rex_block)"; W="$(_sg_field widget-orch .rex_window)"
  "$CEL_REX_BIN" window new -s "$S" owner --cwd "$WS" -- sleep 300 >/dev/null || { _sg_down; return 1; }
  "$CEL_REX_BIN" block close -s "$S" -w "$W" "$B" >/dev/null || { _sg_down; return 1; }
  rex_generation_tick >/dev/null 2>&1
  assert_eq "$(_sg_windows "$S")" owner || { echo 'the owner window or its session went'; _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "$S" || { echo 'the product record went'; _sg_down; return 1; }
  _sg_down
}

# A PRODUCT SESSION WITH A LIVE AGENT IS KEPT, with its record and its window.
test_steward_tick_keeps_a_product_session_with_a_live_agent() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S
  S="$(_sg_field widget-orch .rex_session)"
  rex_generation_tick >/dev/null 2>&1
  assert_eq "$(_sg_windows "$S")" widget-orch || { _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "$S" || { _sg_down; return 1; }
  _sg_down
}

# A SESSION A LAUNCH IS USING IS NOT CLOSED. The agent's terminal has gone, but
# its receipt is locked by a launch in progress: the tick leaves the session
# alone, and closes it once that launch has let go.
test_steward_tick_never_closes_a_session_a_launch_holds() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S B W f holder i=0
  S="$(_sg_field widget-orch .rex_session)"; B="$(_sg_field widget-orch .rex_block)"; W="$(_sg_field widget-orch .rex_window)"
  f="$CEL_REX_STATE/widget-orch.json"
  "$CEL_REX_BIN" block close -s "$S" -w "$W" "$B" >/dev/null || { _sg_down; return 1; }
  ( exec 9>"$f.lock"; flock 9; exec sleep 30 ) &
  holder=$!
  while flock -n "$f.lock" -c true >/dev/null 2>&1; do sleep 0.05; i=$((i + 1)); [ "$i" -lt 100 ] || break; done
  rex_generation_tick >/dev/null 2>&1
  [ -n "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'a session a launch holds was closed'; kill "$holder"; _sg_down; return 1; }
  kill "$holder"; wait "$holder" 2>/dev/null || true
  rex_generation_tick >/dev/null 2>&1
  [ -z "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'the session was kept after the launch let go'; _sg_down; return 1; }
  _sg_down
}

# THE SWEEP CLOSES ONLY A PRODUCT'S SESSION. A zero-window session no product
# record names - one Celestial did not make for a product - is not Celestial's to
# close, however empty: the tick keeps it.
test_steward_tick_keeps_an_empty_session_that_is_not_a_product_session() {
  _sg_setup
  local out s b
  out="$("$CEL_REX_BIN" new stray --cwd "$RT" -- sleep 300)" || { _sg_down; return 1; }
  s="$(jq -r '.session_id' <<<"$out")"; b="$(jq -r '.initial_windows[0].block_ids[0]' <<<"$out")"
  "$CEL_REX_BIN" block close -s "$s" "$b" >/dev/null || { echo 'fixture: block close failed'; _sg_down; return 1; }
  rex_generation_tick >/dev/null 2>&1
  [ -n "$(jq -r --arg s "$s" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'an empty session that is not a product session was closed'; _sg_down; return 1; }
  _sg_down
}

# A RESTART IN PROGRESS IS NOT SWEPT. A product agent's restart moves its receipt
# aside (.replacing) and stops the old terminal before its window is opened: the
# session is empty and names no receipt in that gap. The tick keeps it.
test_steward_tick_keeps_a_product_session_while_a_restart_holds_its_receipt_aside() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S B W
  S="$(_sg_field widget-orch .rex_session)"; B="$(_sg_field widget-orch .rex_block)"; W="$(_sg_field widget-orch .rex_window)"
  "$CEL_REX_BIN" block close -s "$S" -w "$W" "$B" >/dev/null || { _sg_down; return 1; }
  mv "$CEL_REX_STATE/widget-orch.json" "$CEL_REX_STATE/widget-orch.json.replacing" || { _sg_down; return 1; }
  rex_generation_tick >/dev/null 2>&1
  [ -n "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'the session of a restart in progress was closed'; _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "$S" || { echo 'its record was settled'; _sg_down; return 1; }
  _sg_down
}

# A PRODUCT RECORD A LAUNCH HOLDS IS NOT SWEPT. The record's lock is what a
# launch takes to open its window; while another process holds it, the tick
# keeps the session and its record.
test_steward_tick_keeps_a_product_session_whose_record_lock_a_launch_holds() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S B W lk holder i=0
  S="$(_sg_field widget-orch .rex_session)"; B="$(_sg_field widget-orch .rex_block)"; W="$(_sg_field widget-orch .rex_window)"
  "$CEL_REX_BIN" block close -s "$S" -w "$W" "$B" >/dev/null || { _sg_down; return 1; }
  lk="$(_rex_product_dir)/alpha__widget.lock"
  ( exec 9>"$lk"; flock 9; exec sleep 30 ) &
  holder=$!
  while flock -n "$lk" -c true >/dev/null 2>&1; do sleep 0.05; i=$((i + 1)); [ "$i" -lt 100 ] || break; done
  rex_generation_tick >/dev/null 2>&1
  [ -n "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'a session whose record a launch holds was closed'; kill "$holder"; _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "$S" || { kill "$holder"; _sg_down; return 1; }
  kill "$holder"; wait "$holder" 2>/dev/null || true
  _sg_down
}

# A LAUNCH'S ADMISSION IS NOT SWEPT. While launch.lock is held (a launch in its
# admission), the tick closes nothing; once it is let go, the empty session goes.
test_steward_tick_closes_nothing_while_a_launch_holds_its_admission() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S B W holder i=0
  S="$(_sg_field widget-orch .rex_session)"; B="$(_sg_field widget-orch .rex_block)"; W="$(_sg_field widget-orch .rex_window)"
  "$CEL_REX_BIN" block close -s "$S" -w "$W" "$B" >/dev/null || { _sg_down; return 1; }
  ( exec 9>"$CEL_REX_STATE/launch.lock"; flock 9; exec sleep 30 ) &
  holder=$!
  while flock -n "$CEL_REX_STATE/launch.lock" -c true >/dev/null 2>&1; do sleep 0.05; i=$((i + 1)); [ "$i" -lt 100 ] || break; done
  rex_generation_tick >/dev/null 2>&1
  [ -n "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'a session was closed under a held launch admission'; kill "$holder"; _sg_down; return 1; }
  kill "$holder"; wait "$holder" 2>/dev/null || true
  rex_generation_tick >/dev/null 2>&1
  [ -z "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'the session was kept after the admission let go'; _sg_down; return 1; }
  _sg_down
}

# A PRODUCT RECORD'S LOCK, LET GO, LETS THE SESSION GO. A launch holding the
# record's lock keeps an empty product session; once it lets go, the next tick
# closes the session and settles its record.
test_steward_tick_closes_an_empty_product_session_once_its_record_lock_is_let_go() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S B W lk holder i=0
  S="$(_sg_field widget-orch .rex_session)"; B="$(_sg_field widget-orch .rex_block)"; W="$(_sg_field widget-orch .rex_window)"
  "$CEL_REX_BIN" block close -s "$S" -w "$W" "$B" >/dev/null || { _sg_down; return 1; }
  lk="$(_rex_product_dir)/alpha__widget.lock"
  ( exec 9>"$lk"; flock 9; exec sleep 30 ) &
  holder=$!
  while flock -n "$lk" -c true >/dev/null 2>&1; do sleep 0.05; i=$((i + 1)); [ "$i" -lt 100 ] || break; done
  rex_generation_tick >/dev/null 2>&1
  [ -n "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'the session was closed under its record lock'; kill "$holder" 2>/dev/null; _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "$S" || { kill "$holder" 2>/dev/null; _sg_down; return 1; }
  kill "$holder"; wait "$holder" 2>/dev/null || true
  rex_generation_tick >/dev/null 2>&1
  [ -z "$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'the session was kept after its record lock was let go'; _sg_down; return 1; }
  assert_eq "$(rex_product_session_ids)" "" || { echo 'its record was kept'; _sg_down; return 1; }
  _sg_down
}

# A SESSION CELESTIAL DOES NOT MANAGE COSTS THE TICK NO REX CALL. With a product
# session in place, a zero-window session no product record names is never asked
# about: the sweep takes only the sessions it manages.
test_steward_tick_makes_no_rex_call_for_a_session_no_product_names() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local out s
  out="$("$CEL_REX_BIN" new stray --cwd "$RT" -- sleep 300)" || { _sg_down; return 1; }
  s="$(jq -r '.session_id' <<<"$out")"
  : > "$FAKE_REX_DIR/calls"
  rex_generation_tick >/dev/null 2>&1
  ! grep -qxF "session inspect $s --json" "$FAKE_REX_DIR/calls" \
    || { echo 'the tick asked Rex about a session no product record names'; _sg_down; return 1; }
  [ -n "$(jq -r --arg s "$s" '.sessions[] | select(.session_id == $s) | .session_id' "$FAKE_REX_DIR/state.json")" ] \
    || { echo 'the session no product names was closed'; _sg_down; return 1; }
  _sg_down
}

# ONE LOOK AT A SESSION FOR ALL ITS AGENTS (b263). Three agents share a product's
# session: following their receipts asks Rex about it once, changes nothing and
# leaves their files as they are. One whose window has moved is still followed.
test_rex_receipts_of_one_session_are_followed_with_one_look_at_it() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  _sg_reviewer >/dev/null || { _sg_down; return 1; }
  _sg_host widget-lead 2>/dev/null >/dev/null || true
  local S n before f
  S="$(_sg_field widget-orch .rex_session)"
  n="$(grep -l "\"$S\"" "$CEL_REX_STATE"/*.json | wc -l)"
  [ "$n" -ge 2 ] || { echo "fixture: $n receipts name the session"; _sg_down; return 1; }
  before="$(cd "$CEL_REX_STATE" && stat -c '%n %i %Y' ./*.json)"
  : > "$FAKE_REX_DIR/calls"
  _rex_follow_receipts >/dev/null 2>&1 || true
  assert_eq "$(grep -cxF "session inspect $S --json" "$FAKE_REX_DIR/calls")" 1 || { cat "$FAKE_REX_DIR/calls"; _sg_down; return 1; }
  assert_eq "$(cd "$CEL_REX_STATE" && stat -c '%n %i %Y' ./*.json)" "$before" || { echo 'a receipt in its place was rewritten'; _sg_down; return 1; }
  # a receipt that names the wrong window of the right session goes to the old path, and is put right
  f="$CEL_REX_STATE/widget-orch.json"; n="$(jq -r .rex_window "$f")"
  jq '.rex_window = "window:elsewhere"' "$f" > "$RT/r" && cat "$RT/r" > "$f"
  _rex_follow_receipts >/dev/null 2>&1 || true
  assert_eq "$(jq -r .rex_window "$f")" "$n" || { echo 'a stale window was left'; _sg_down; return 1; }
  _sg_down
}
# A RECEIPT THAT CANNOT BE READ does not take the others with it, and is itself
# never read as one: the lines still have one a file, in order.
test_rex_receipt_lines_name_an_unreadable_one_among_the_others() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local want
  want="$(_rex_receipt_lines)"
  assert_eq "$(cut -d $'\x1f' -f 2,5,9 <<<"$want" | tr '\037' ' ')" "1 window $(_sg_field widget-orch .cwd)" || { _sg_down; return 1; }
  printf '{"name": "a' > "$CEL_REX_STATE/a-torn.json"
  : > "$CEL_REX_STATE/b-empty.json"
  printf '{"name":"z","pid":1,"pid_start":"5"}' > "$CEL_REX_STATE/z-init.json"
  assert_eq "$(_rex_receipt_lines | tr '\037' ' ')" "$(printf '%s\n' "$CEL_REX_STATE/a-torn.json 0" "$CEL_REX_STATE/b-empty.json 0" "$(tr '\037' ' ' <<<"$want")" "$CEL_REX_STATE/z-init.json 0")" \
    || { _sg_down; return 1; }
  ! _rex_live_generation >/dev/null || { echo 'an unreadable receipt was passed over'; _sg_down; return 1; }
  ! rex_agent_list >/dev/null || { echo 'a roster was given over an unreadable receipt'; _sg_down; return 1; }
  # an empty file and one of two records are not two receipts because they give two lines between them
  rm -f "$CEL_REX_STATE/a-torn.json" "$CEL_REX_STATE/z-init.json"
  cat "$CEL_REX_STATE/widget-orch.json" "$CEL_REX_STATE/widget-orch.json" > "$CEL_REX_STATE/c-two.json"
  ! _rex_live_generation >/dev/null || { echo 'two records in one file made up for an empty one'; _sg_down; return 1; }
  rm -f "$CEL_REX_STATE/b-empty.json"
  assert_eq "$(_rex_live_generation | jq -c 'map(.name)')" '["widget-orch"]' || { _sg_down; return 1; }
  _sg_down
}
# AN AGENT THAT STOPS WHILE THE RECEIPTS ARE READ has none by the time it is looked
# at. It is not an unreadable one, which would leave every check of the pass
# without an answer, and nothing is said or written down about it.
test_rex_receipt_removed_during_a_read_is_passed_over() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local gone="$CEL_REX_STATE/a-gone.json" own="$CEL_REX_STATE/widget-orch.json" want roster lines
  want="$(_rex_receipt_lines)"; roster="$(rex_agent_list)" || { _sg_down; return 1; }
  # between the list of files and the read of them
  cp "$own" "$gone"
  assert_eq "$(jq() { rm -f -- "$gone"; command jq "$@"; }; _rex_receipt_lines)" "$want" || { _sg_down; return 1; }
  cp "$own" "$gone"
  ( jq() { rm -f -- "$gone"; command jq "$@"; }; _rex_live_generation >/dev/null ) || { echo 'a removed receipt read as an unreadable one'; _sg_down; return 1; }
  # between its line and the next look at it: the roster, then the follower
  cp "$own" "$gone"; lines="$(_rex_receipt_lines)"
  assert_eq "$(wc -l <<<"$lines" | tr -d ' ')" 2
  assert_eq "$(_rex_receipt_lines() { printf '%s\n' "$lines"; rm -f -- "$gone"; }; rex_agent_list)" "$roster" || { _sg_down; return 1; }
  jq '.pid_start = "1" | .rex_block = "block:nowhere"' "$own" > "$gone"; lines="$(_rex_receipt_lines)"
  assert_eq "$(_rex_receipt_lines() { printf '%s\n' "$lines"; rm -f -- "$gone"; }; _rex_follow_receipts 2>&1)" "" || { _sg_down; return 1; }
  assert_eq "$(cd "$CEL_REX_STATE" && find . -name 'a-gone*' -o -name .unplaced)" "" || { _sg_down; return 1; }
  _sg_down
}

# AN UNPLACED RECEIPT WHOSE SESSION IS GONE IS NOT SCANNED AGAIN. Its block is in
# no session, so the first tick names it once. While Rex no longer lists its
# recorded session, a later tick asks Rex about no session for it.
test_steward_tick_does_not_scan_sessions_for_an_unplaced_receipt_whose_session_is_gone() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local S B
  S="$(_sg_field widget-orch .rex_session)"; B="$(_sg_field widget-orch .rex_block)"
  "$CEL_REX_BIN" kill "$S" >/dev/null || { echo 'fixture: kill failed'; _sg_down; return 1; }
  rex_generation_tick >/dev/null 2>&1
  assert_eq "$(cat "$CEL_REX_STATE/.unplaced")" "$(printf 'widget-orch\t%s' "$B")" \
    || { echo 'the block was not named once'; _sg_down; return 1; }
  : > "$FAKE_REX_DIR/calls"
  rex_generation_tick >/dev/null 2>&1
  ! grep -q '^session inspect ' "$FAKE_REX_DIR/calls" \
    || { echo 'the tick asked Rex about sessions for an unplaced receipt'; grep '^session inspect ' "$FAKE_REX_DIR/calls"; _sg_down; return 1; }
  assert_eq "$(cat "$CEL_REX_STATE/.unplaced")" "$(printf 'widget-orch\t%s' "$B")" \
    || { echo 'the block left the named list'; _sg_down; return 1; }
  _sg_down
}

# SEVERAL NAMED TERMINALS SHARE ONE LOOK (b263). Each is in no session, though its
# recorded session is still listed. Once both are named, a pass inspects each session
# once, not once for each of them, and one that is found again leaves the list.
test_steward_tick_looks_once_for_all_the_terminals_it_has_named() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local own="$CEL_REX_STATE/widget-orch.json" n out
  for n in a b; do
    jq --arg n "$n-lost" '.name = $n | .pid_start = "1" | .rex_block = ("block:" + $n)' "$own" > "$CEL_REX_STATE/$n-lost.json"
  done
  out="$(_rex_follow_receipts 2>&1)"
  assert_eq "$(grep -c 'is in no Rex session' <<<"$out")" 2 || { printf '%s\n' "$out"; _sg_down; return 1; }
  : > "$FAKE_REX_DIR/calls"
  assert_eq "$(_rex_follow_receipts 2>&1)" "" || { _sg_down; return 1; }
  assert_eq "$(cat "$CEL_REX_STATE/.unplaced")" "$(printf 'a-lost\tblock:a-lost\nb-lost\tblock:b-lost')" || { _sg_down; return 1; }
  grep -q '^session inspect ' "$FAKE_REX_DIR/calls" || { echo 'the named terminals were not looked for'; _sg_down; return 1; }
  assert_eq "$(grep '^session inspect ' "$FAKE_REX_DIR/calls" | sort | uniq -d)" "" || { cat "$FAKE_REX_DIR/calls"; _sg_down; return 1; }
  # found again, in a window other than the one on record: put right, and no longer named
  jq --arg b "$(_sg_field widget-orch .rex_block)" '.rex_block = $b | .rex_window = "window:elsewhere"' "$CEL_REX_STATE/a-lost.json" > "$RT/r" && cat "$RT/r" > "$CEL_REX_STATE/a-lost.json"
  printf 'a-lost\t%s\nb-lost\tblock:b-lost\n' "$(_sg_field widget-orch .rex_block)" > "$CEL_REX_STATE/.unplaced"
  assert_eq "$(_rex_follow_receipts 2>&1)" "" || { _sg_down; return 1; }
  assert_eq "$(cat "$CEL_REX_STATE/.unplaced")" "$(printf 'b-lost\tblock:b-lost')" || { _sg_down; return 1; }
  assert_eq "$(jq -r .rex_window "$CEL_REX_STATE/a-lost.json")" "$(_sg_field widget-orch .rex_window)" || { echo 'its window was not put right'; _sg_down; return 1; }
  # Rex failing on a session proves nothing about it: the list stays as it was
  assert_eq "$(_rex_session_blocks() { return 2; }; _rex_locate_block() { return 2; }; _rex_follow_receipts 2>&1)" "" || { _sg_down; return 1; }
  assert_eq "$(cat "$CEL_REX_STATE/.unplaced")" "$(printf 'b-lost\tblock:b-lost')" || { _sg_down; return 1; }
  _sg_down
}

# A RECEIPT WHOSE PID IS GONE WHILE REX'S TERMINAL STILL RUNS THE AGENT (b158):
# the recorded pid is a process that has exited, and the live runtime is still
# the program in the block Rex reports for the receipt.
_sg_stale_pid() { # <name>: the runtime must have started (its proof is its launch environment) before the pid goes stale
  local f="$CEL_REX_STATE/$1.json" dead tmp i
  for ((i = 0; i < 100; i++)); do _rex_receipt_runtime "$f" >/dev/null 2>&1 && break; sleep 0.1; done
  _rex_receipt_runtime "$f" >/dev/null 2>&1 || return 1
  sleep 0 & dead=$!; wait "$dead" 2>/dev/null || true
  tmp="$(mktemp "$CEL_REX_STATE/.stale.XXXXXX")" || return 1
  jq --argjson p "$dead" '.pid = $p' "$f" > "$tmp" && mv -f -- "$tmp" "$f"
}
# THE LAUNCH SCRIPT STOPPED BEFORE ITS RUNTIME (the b158 flake under CI load). The
# launch script writes its pid, then waits for its receipt and only then exec's its
# runtime, the first moment it carries the launch's environment. Here the test stops
# that script as it publishes its pid, so the receipt is published while the script
# has no runtime yet. _sg_continue lets it go on.
_sg_stop_at_pid_file() { # <name>: the stopped pid is kept in $RT/<name>.stopped
  local pidf="$CEL_REX_STATE/$1.json.pid" k
  ( for ((k = 0; k < 1000; k++)); do [ -s "$pidf" ] && break; sleep 0.01; done
    [ -s "$pidf" ] || exit 0
    p="$(cat "$pidf")"; printf '%s' "$p" > "$RT/$1.stopped"; kill -STOP "$p" ) &
}
_sg_continue() { # <name>
  local p; p="$(cat "$RT/$1.stopped" 2>/dev/null)" || return 0
  [ -z "$p" ] || kill -CONT "$p" 2>/dev/null || true
}

# b158 a1. An orchestrator whose receipt pid is gone, while Rex still lists its
# session and its runtime runs in the terminal, is live: a second orchestrator
# for its product is refused as for any live agent, and nothing is opened.
test_rex_orchestrator_with_a_stale_receipt_pid_is_live_so_a_second_is_refused() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local host out rc=0 before
  host="$(_sg_field widget-orch .rex_session)"
  _sg_stale_pid widget-orch
  before="$(wc -l < "$FAKE_REX_DIR/calls")"
  out="$(cd "$WS" && cmd_run orchestrator --product widget --session-backend rex 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a second orchestrator started beside a live one: $out"; _sg_down; return 1; }
  assert_contains "$out" "already" || { echo "refusal does not say the agent is live: $out"; _sg_down; return 1; }
  ! tail -n +"$((before + 1))" "$FAKE_REX_DIR/calls" | grep -qE '^(new |window new |split )' \
    || { echo 'a launch was made beside the live orchestrator'; _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 1 || { _sg_down; return 1; }
  assert_eq "$(_sg_windows "$host")" widget-orch || { _sg_down; return 1; }
  _sg_down
}

# b158 a2. A steward tick corrects a stale receipt pid to the runtime Rex shows in
# the receipt's own terminal, so the receipt and every later check see that process.
test_rex_stale_receipt_pid_is_corrected_from_the_live_terminal_on_the_steward_tick() {
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local f="$CEL_REX_STATE/widget-orch.json" live
  live="$(jq -r .pid "$f")"
  _sg_stale_pid widget-orch
  _rex_live "$f" && { echo 'fixture: the receipt is still live'; _sg_down; return 1; }
  _rex_follow_receipts >/dev/null 2>&1 || true
  assert_eq "$(jq -r .pid "$f")" "$live" || { echo "receipt pid was not corrected to $live"; _sg_down; return 1; }
  _rex_live "$f" || { echo 'the corrected receipt is not live'; _sg_down; return 1; }
  cel_agent_list | jq -e '.result.agents[] | select(.name == "widget-orch")' >/dev/null \
    || { echo 'the inventory does not list the corrected agent'; _sg_down; return 1; }
  _sg_down
}
# THE PRE-EXEC WINDOW (b158 flake under CI load): a steward tick that runs while the
# launch script has published its receipt but has not exec'd its runtime finds no
# runtime to prove, so it corrects nothing; once the runtime has started, the same
# tick corrects the pid to it. The test stops the launch script to hold the window.
test_rex_steward_tick_corrects_a_stale_pid_only_once_the_launch_has_started_its_runtime() {
  _sg_setup
  _sg_stop_at_pid_file widget-orch
  _sg_host || { _sg_down; return 1; }
  local i f="$CEL_REX_STATE/widget-orch.json" live dead tmp
  for ((i = 0; i < 50; i++)); do [ -s "$RT/widget-orch.stopped" ] && break; sleep 0.05; done
  [ -s "$RT/widget-orch.stopped" ] || { echo 'fixture: the launch script was not stopped'; _sg_continue widget-orch; _sg_down; return 1; }
  live="$(jq -r .pid "$f")"
  sleep 0 & dead=$!; wait "$dead" 2>/dev/null || true
  tmp="$(mktemp "$CEL_REX_STATE/.stale.XXXXXX")"
  jq --argjson p "$dead" '.pid = $p' "$f" > "$tmp" && mv -f -- "$tmp" "$f"
  _rex_follow_receipts >/dev/null 2>&1 || true
  assert_eq "$(jq -r .pid "$f")" "$dead" || { echo 'a pid was corrected before its launch had a runtime'; _sg_continue widget-orch; _sg_down; return 1; }
  _sg_continue widget-orch
  for ((i = 0; i < 100; i++)); do _rex_receipt_runtime "$f" >/dev/null 2>&1 && break; sleep 0.1; done
  _rex_follow_receipts >/dev/null 2>&1 || true
  assert_eq "$(jq -r .pid "$f")" "$live" || { echo "the pid was not corrected to the runtime $live"; _sg_down; return 1; }
  _sg_down
}

# A terminal Rex restored after a restart holds only the idle login shell: the
# agent in it is dead, so its stale receipt does not make it live and a relaunch
# comes back into that terminal as before.
test_rex_stale_receipt_over_a_restored_idle_shell_is_not_live() {
  needs_proc_children || return 0
  _sg_setup
  _sg_host || { _sg_down; return 1; }
  local f="$CEL_REX_STATE/widget-orch.json" B
  B="$(_sg_field widget-orch .rex_block)"
  _sg_stale_pid widget-orch
  # Rex restored the terminal with its login shell: the same process, named as the shell.
  jq --arg b "$B" '.shells[$b] = true' "$FAKE_REX_DIR/state.json" > "$RT/s" && cp "$RT/s" "$FAKE_REX_DIR/state.json"
  export CEL_REX_LOGIN_SHELL=sleep FAKE_REX_SHELL=sleep
  _rex_follow_receipts >/dev/null 2>&1 || true
  unset CEL_REX_LOGIN_SHELL FAKE_REX_SHELL
  _rex_live "$f" && { echo 'an idle restored shell made a dead agent live'; _sg_down; return 1; }
  _sg_down
}

# A LAUNCH WHOSE RECEIPT IS ABSENT OR UNREADABLE PRINTS NO jq ERROR (b158): the
# admission reads the receipt's pid through jq, and a missing or corrupt receipt is
# a normal state, not a diagnostic. A new name opens normally; a corrupt receipt is
# refused with its own message.
test_rex_launch_with_no_receipt_or_a_corrupt_one_prints_no_jq_error() {
  _sg_setup
  local out rc=0
  out="$( ( env_role=solo wsdir="$WS" _REX_PRODUCT=widget _rex_launch widget-orch omp "$WS/repos/widget" widget "env CEL_ROLE=solo" ) 2>&1 )" || rc=$?
  [ "$rc" = 0 ] || { echo "first launch failed: $out"; _sg_down; return 1; }
  grep -q 'jq:' <<<"$out" && { echo "a first launch printed a jq error: $out"; _sg_down; return 1; }
  _sg_down

  _sg_setup
  printf '{broken' > "$CEL_REX_STATE/widget-orch.json"
  out="$( ( env_role=solo wsdir="$WS" _REX_PRODUCT=widget _rex_launch widget-orch omp "$WS/repos/widget" widget "env CEL_ROLE=solo" ) 2>&1 )" || true
  grep -q 'jq:' <<<"$out" && { echo "a corrupt receipt printed a jq error: $out"; _sg_down; return 1; }
  grep -q 'unreadable Rex receipt' <<<"$out" || { echo "a corrupt receipt was not refused by name: $out"; _sg_down; return 1; }
  _sg_down
}

# THE SWEEP NEVER CLOSES A SESSION IT CANNOT READ. A window with no layers, and a
# window whose blocks cannot be read (a jq error), are not idle: the pair list came
# out empty on a jq error, and an empty list counts as idle. An empty product
# session still closes, so the control shows the sweep works at all.
test_rex_sweep_keeps_a_product_session_whose_windows_it_cannot_read() {
  _sg_setup
  local S1="session:bad-layers" S2="session:bad-blocks" S3="session:empty" kills="$RT/kills"
  rex_product_session_write alpha widget "$S1" widget created
  rex_product_session_write alpha gadget "$S2" gadget created
  rex_product_session_write alpha gizmo "$S3" gizmo created
  : > "$kills"
  _rex_cli() {
    case "$*" in
      *" ls --json") printf '{"sessions":[{"session_id":"%s"},{"session_id":"%s"},{"session_id":"%s"}]}' "$S1" "$S2" "$S3" ;;
      *"session inspect $S1 --json") printf '{"session_id":"%s","windows":[{"window_id":"window:1","label":"x"}]}' "$S1" ;;
      *"session inspect $S2 --json") printf '{"session_id":"%s","windows":[{"window_id":"window:2","label":"y","layers":[{"layer_id":"layer:2","blocks":"broken"}]}]}' "$S2" ;;
      *"session inspect $S3 --json") printf '{"session_id":"%s"}' "$S3" ;;
      *"kill "*) printf '%s\n' "$*" >> "$kills" ;;
      *) return 1 ;;
    esac
  }
  _rex_sweep_sessions >/dev/null 2>&1 || true
  assert_eq "$(sort -u "$kills")" "--autostart=false kill $S3" \
    || { echo 'the sweep closed a session it could not read, or kept the empty one'; _sg_down; return 1; }
  _sg_down
}

# A SESSION CLOSE LOCKS EVERY RECEIPT THAT NAMES ONE OF ITS BLOCKS, past a layer with no
# blocks. The session's one window has an empty layer beside the layer holding a dead
# agent's restored idle shell; that agent's receipt still names the session it was in
# before, so only its block ties it to this one. While a launch holds that receipt the
# session is kept; once the launch is done, the same idle session closes.
test_rex_sweep_keeps_a_session_while_a_launch_holds_a_receipt_for_a_block_past_an_empty_layer() {
  needs_proc_children || return 0
  _sg_setup
  local S="session:held" B="block:held" kills="$RT/kills" f="$CEL_REX_STATE/widget-orch.json" shell dead hold
  rex_product_session_write alpha widget "$S" widget created
  sleep 300 & shell=$!
  sleep 0 & dead=$!; wait "$dead" 2>/dev/null || true
  jq -n --arg b "$B" --argjson p "$dead" '{name: "widget-orch", pid: $p, pid_start: "1", rex_block: $b, rex_session: "session:before"}' > "$f"
  : > "$kills"
  export CEL_REX_LOGIN_SHELL=sleep
  _rex_cli() {
    case "$*" in
      *" ls --json") printf '{"sessions":[{"session_id":"%s"}]}' "$S" ;;
      *"session inspect $S --json") printf '{"session_id":"%s","windows":[{"window_id":"window:1","layers":[{"layer_id":"layer:float"},{"layer_id":"layer:1","blocks":[{"block_id":"%s"}]}]}]}' "$S" "$B" ;;
      *"block call process"*) printf '{"child":{"pid":%s,"name":"sleep"},"foreground":{"pid":%s,"name":"sleep"}}' "$shell" "$shell" ;;
      *"kill "*) printf '%s\n' "$*" >> "$kills" ;;
      *) return 1 ;;
    esac
  }
  exec {hold}>"$f.lock"; flock "$hold"
  _rex_sweep_sessions >/dev/null 2>&1 || true
  exec {hold}>&-
  [ ! -s "$kills" ] || { echo "the sweep closed a session while a launch held a receipt naming its block: $(cat "$kills")"; unset CEL_REX_LOGIN_SHELL; kill "$shell"; _sg_down; return 1; }
  [ -e "$CEL_REX_STATE/product-sessions/alpha__widget.json" ] || { echo 'the product record went with a kept session'; unset CEL_REX_LOGIN_SHELL; kill "$shell"; _sg_down; return 1; }
  _rex_sweep_sessions >/dev/null 2>&1 || true
  unset CEL_REX_LOGIN_SHELL; kill "$shell"
  assert_eq "$(sort -u "$kills")" "--autostart=false kill $S" || { echo 'an idle session with an empty layer was kept once the launch was done'; _sg_down; return 1; }
  _sg_down
}

# A SESSION CLOSE THAT CANNOT READ A SESSION'S BLOCKS LEAVES IT, EVEN WHEN A SECOND READ
# WOULD CALL IT IDLE. The blocks are what it locks: a dead agent's restored idle shell
# whose receipt still names the session it was in before is tied to this one only by its
# block. Rex's first answer has a block that is not a block (a jq error); every later
# answer shows that shell alone, idle. While a launch holds that agent's receipt the
# session is kept, and every product record and receipt is as it was. Once the launch is
# done and the blocks read, the same session closes.
test_rex_session_close_keeps_a_session_whose_windows_it_cannot_read() {
  needs_proc_children || return 0
  _sg_setup
  local S="session:unread" B="block:1" kills="$RT/kills" reads="$RT/reads" f="$CEL_REX_STATE/widget-orch.json" shell dead hold snap
  rex_product_session_write alpha widget "$S" widget created
  sleep 300 & shell=$!
  sleep 0 & dead=$!; wait "$dead" 2>/dev/null || true
  jq -n --arg b "$B" --argjson p "$dead" '{name: "widget-orch", pid: $p, pid_start: "1", rex_block: $b, rex_session: "session:before"}' > "$f"
  snap="$(cat "$CEL_REX_STATE"/*.json "$CEL_REX_STATE"/product-sessions/*.json | sha256sum)"
  : > "$kills"; : > "$reads"
  export CEL_REX_LOGIN_SHELL=sleep
  _rex_cli() {
    case "$*" in
      *" ls --json") printf '{"sessions":[{"session_id":"%s"}]}' "$S" ;;
      *"session inspect $S --json")
        printf 'read\n' >> "$reads"
        if [ "$(wc -l < "$reads")" = 1 ]; then
          printf '{"session_id":"%s","windows":[{"window_id":"window:1","layers":[{"layer_id":"layer:1","blocks":["broken",{"block_id":"%s"}]}]}]}' "$S" "$B"
        else
          printf '{"session_id":"%s","windows":[{"window_id":"window:1","layers":[{"layer_id":"layer:1","blocks":[{"block_id":"%s"}]}]}]}' "$S" "$B"
        fi ;;
      *"block call process"*) printf '{"child":{"pid":%s,"name":"sleep"},"foreground":{"pid":%s,"name":"sleep"}}' "$shell" "$shell" ;;
      *"kill "*) printf '%s\n' "$*" >> "$kills" ;;
      *) return 1 ;;
    esac
  }
  exec {hold}>"$f.lock"; flock "$hold"
  _rex_session_close "$S" >/dev/null 2>&1 || true
  exec {hold}>&-
  [ ! -s "$kills" ] || { echo "the close went on past blocks it could not read, and closed the session while a launch held the receipt of the agent in it: $(cat "$kills")"; unset CEL_REX_LOGIN_SHELL; kill "$shell"; _sg_down; return 1; }
  assert_eq "$(cat "$CEL_REX_STATE"/*.json "$CEL_REX_STATE"/product-sessions/*.json | sha256sum)" "$snap" || { echo 'a record or a receipt changed'; unset CEL_REX_LOGIN_SHELL; kill "$shell"; _sg_down; return 1; }
  _rex_session_close "$S" >/dev/null 2>&1 || true
  unset CEL_REX_LOGIN_SHELL; kill "$shell"
  assert_eq "$(sort -u "$kills")" "--autostart=false kill $S" || { echo 'an idle session whose blocks read was kept'; _sg_down; return 1; }
  _sg_down
}

# A SANDBOXED LANE'S FINISHED WINDOW. Each lane is a window of the product's session,
# its receipt naming its sandbox; its program has ended unless a test says it runs.
_sg_lane() { # <name> <sandbox id> [running]
  ( env_role=solo wsdir="$WS" _REX_PRODUCT=widget \
    _rex_launch "$1" omp "$WS/repos/widget" "$1" "env CEL_ROLE=solo" ) >/dev/null 2>&1 || return 1
  local f="$CEL_REX_STATE/$1.json" i
  jq --arg s "$2" '.sandbox = $s' "$f" > "$RT/lane" && chmod 600 "$RT/lane" && mv "$RT/lane" "$f"
  [ "${3:-}" != running ] || return 0
  kill "$(jq -r .pid "$f")"
  for i in {1..50}; do _rex_live "$f" || return 0; sleep 0.1; done
  return 1
}
_sg_sandboxes() { # <id> <state> <saved: true|false|none|behind>...: what cel sandbox list --all answers
  local e
  mkdir -p "$RT/celroot/bin"
  for e in "$CEL_ROOT"/*; do [ "${e##*/}" = bin ] || ln -sfn "$e" "$RT/celroot/${e##*/}"; done
  while [ $# -ge 3 ]; do
    jq -n --arg id "$1" --arg st "$2" --arg sv "$3" '{id:$id,state:$st,life:(if $sv == "none" then {}
      elif $sv == "behind" then {saved:{at:1,complete:true,working:true}} else {saved:{at:1,complete:($sv == "true")}} end)}'
    shift 3
  done | jq -s . > "$RT/sandboxes.json"
  printf '#!/bin/bash\necho "$*" >> %q\n[ "$*" = "sandbox list --all" ] && exec cat %q\nexit 1\n' "$RT/cel-calls" "$RT/sandboxes.json" > "$RT/celroot/bin/cel"
  chmod +x "$RT/celroot/bin/cel"
}
_sg_tick() { CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null 2>&1; }

test_rex_sweep_closes_a_lanes_window_once_its_sandbox_is_gone_and_saved() {
  _sg_setup
  _sg_host && _sg_lane widget-done sb-done && _sg_lane widget-shut sb-shut || { echo 'fixture: no lanes'; _sg_down; return 1; }
  local host; host="$(_sg_field widget-orch .rex_session)"
  # one lane's window was closed by hand: only its receipt is left
  "$CEL_REX_BIN" window close -s "$host" "$(_sg_field widget-shut .rex_window)" >/dev/null || { _sg_down; return 1; }
  _sg_sandboxes sb-done destroyed true sb-shut destroyed true
  _sg_tick; _sg_tick
  assert_eq "$(_sg_windows "$host")" widget-orch || { echo 'the finished window was kept'; _sg_down; return 1; }
  [ ! -e "$CEL_REX_STATE/widget-done.json" ] && [ ! -e "$CEL_REX_STATE/widget-shut.json" ] \
    || { echo 'a receipt of a window that is gone was kept'; _sg_down; return 1; }
  # nothing finished is left to judge: the records are not read again
  : > "$RT/cel-calls"; _sg_tick
  assert_eq "$(cat "$RT/cel-calls")" "" || { _sg_down; return 1; }
  # a receipt that does not parse, first in the folder, stops no other lane's
  _sg_lane widget-late sb-done || { _sg_down; return 1; }
  printf '{"sandbox":"sb-done",' > "$CEL_REX_STATE/aa-torn.json"
  CEL_ROOT="$RT/celroot" _rex_sweep_sandbox_windows >/dev/null 2>&1; rm -f "$CEL_REX_STATE/aa-torn.json"
  assert_eq "$(_sg_windows "$host")" widget-orch || { echo 'a torn receipt stopped the sweep'; _sg_down; return 1; }
  _sg_down
}

# A relaunch holds its receipt's lock while it moves the new receipt in, and Rex can
# answer with something that is no list: neither a window nor a receipt goes then.
test_rex_sweep_leaves_a_lane_that_is_being_relaunched_or_that_rex_does_not_speak_of() {
  _sg_setup
  _sg_host && _sg_lane widget-done sb-done || { echo 'fixture: no lane'; _sg_down; return 1; }
  local host f="$CEL_REX_STATE/widget-done.json" fd
  host="$(_sg_field widget-orch .rex_session)"
  _sg_sandboxes sb-done destroyed true
  exec {fd}>>"$f.lock"; flock -n "$fd" || { _sg_down; return 1; }
  _sg_tick
  assert_contains "$(_sg_windows "$host")" widget-done || { echo 'closed under a launch'; exec {fd}>&-; _sg_down; return 1; }
  exec {fd}>&-
  # the receipt changed hands after the records were read: another sandbox, not in them
  ! _rex_lane_window_close "$f" sb-other >/dev/null || { echo 'closed for another sandbox'; _sg_down; return 1; }
  local answer
  for answer in '' '{}' '{"error":"busy"}' 'null'; do
    ( _rex_cli() { printf '%s' "$answer"; }; ! _rex_lane_window_close "$f" sb-done >/dev/null ) \
      || { echo "closed on the answer [$answer]"; _sg_down; return 1; }
    [ -f "$f" ] || { echo "the receipt went on the answer [$answer]"; _sg_down; return 1; }
  done
  _sg_tick
  assert_eq "$(_sg_windows "$host")" widget-orch || { _sg_down; return 1; }
  _sg_down
}

# Each window here lacks one thing: its work saved, its sandbox gone for good, its
# program ended, or the window to itself.
test_rex_sweep_keeps_a_lanes_window_that_is_not_finished_saved_and_alone() {
  _sg_setup
  _sg_host && _sg_lane widget-unsaved sb-unsaved && _sg_lane widget-nosave sb-nosave && _sg_lane widget-behind sb-behind && _sg_lane widget-failed sb-failed \
    && _sg_lane widget-lost sb-lost && _sg_lane widget-asleep sb-asleep && _sg_lane widget-live sb-live running \
    && _sg_lane widget-shared sb-shared && _sg_lane widget-unknown sb-unknown || { echo 'fixture: no lanes'; _sg_down; return 1; }
  local host before; host="$(_sg_field widget-orch .rex_session)"
  # a terminal the owner opened in a lane's window
  "$CEL_REX_BIN" split -s "$host" -b "$(_sg_field widget-shared .rex_block)" --cwd "$RT" --json -- sleep 300 >/dev/null || { _sg_down; return 1; }
  before="$(_sg_windows "$host")"
  _sg_sandboxes sb-unsaved destroyed false sb-nosave destroyed none sb-behind destroyed behind sb-failed failed true sb-lost lost true \
    sb-asleep stopped true sb-live destroyed true sb-shared destroyed true
  _sg_tick; _sg_tick
  assert_eq "$(_sg_windows "$host")" "$before" || { echo 'a window that should stay was closed'; _sg_down; return 1; }
  assert_eq "$(ls "$CEL_REX_STATE"/widget-*.json | wc -l)" 10 || { _sg_down; return 1; }
  # and nothing closes when the records cannot be read
  printf '#!/bin/bash\nexit 1\n' > "$RT/celroot/bin/cel"
  _sg_lane widget-late sb-shut || { _sg_down; return 1; }
  _sg_tick
  assert_contains "$(_sg_windows "$host")" widget-late || { _sg_down; return 1; }
  _sg_down
}

# THE SWEEP CLOSES AN EMPTY SESSION A CLIENT IS ATTACHED TO, AND TELLS THE OWNER ONCE.
# The owner's Rex app is a client of every session, so a client keeps none. Each
# session the sweep closes is noted; the steward's next tick takes the notes, and a
# tick that takes none reports nothing.
test_rex_sweep_closes_an_attached_empty_session_and_tells_the_owner_once() {
  _sg_setup
  local S3="session:attached" S4="session:empty" kills="$RT/kills" told
  rex_product_session_write alpha gizmo "$S3" gizmo created
  rex_product_session_write alpha gadget "$S4" gadget created
  : > "$kills"
  _rex_cli() {
    case "$*" in
      *" ls --json") printf '{"sessions":[{"session_id":"%s"},{"session_id":"%s"}]}' "$S3" "$S4" ;;
      *"session inspect $S3 --json") printf '{"session_id":"%s","clients":[{"client_id":"c1"}]}' "$S3" ;;
      *"session inspect $S4 --json") printf '{"session_id":"%s"}' "$S4" ;;
      *"kill "*) printf '%s\n' "$*" >> "$kills" ;;
      *) return 1 ;;
    esac
  }
  _rex_sweep_sessions >/dev/null 2>&1 || true
  assert_eq "$(sort -u "$kills")" "$(printf '%s\n' "--autostart=false kill $S3" "--autostart=false kill $S4" | sort)" \
    || { echo 'an attached or an empty session was kept'; _sg_down; return 1; }
  told="$(rex_sweep_notice_tick)"
  assert_eq "$(grep -c . <<<"$told")" 2 || { echo "the owner was not told each session once: $told"; _sg_down; return 1; }
  assert_contains "$told" "$S3" || { _sg_down; return 1; }
  assert_contains "$told" "$S4" || { _sg_down; return 1; }
  assert_eq "$(rex_sweep_notice_tick)" "" || { echo 'the same closing was told twice'; _sg_down; return 1; }
  _sg_down
}

# A SWEEP THAT CLOSES NOTHING TELLS THE OWNER NOTHING: a product session still holding a
# terminal no receipt explains stays, and its tick reports no closed session.
test_rex_sweep_that_closes_nothing_tells_the_owner_nothing() {
  _sg_setup
  local S5="session:busy" kills="$RT/kills"
  rex_product_session_write alpha widget "$S5" widget created
  : > "$kills"
  _rex_cli() {
    case "$*" in
      *" ls --json") printf '{"sessions":[{"session_id":"%s"}]}' "$S5" ;;
      *"session inspect $S5 --json") printf '{"session_id":"%s","windows":[{"window_id":"window:5","layers":[{"layer_id":"layer:5","blocks":[{"block_id":"block:5"}]}]}]}' "$S5" ;;
      *"kill "*) printf '%s\n' "$*" >> "$kills" ;;
      *) return 1 ;;
    esac
  }
  _rex_sweep_sessions >/dev/null 2>&1 || true
  [ ! -s "$kills" ] || { echo "the sweep closed a session with a terminal in it: $(cat "$kills")"; _sg_down; return 1; }
  assert_eq "$(rex_sweep_notice_tick)" "" || { echo 'a sweep that closed nothing reported a session'; _sg_down; return 1; }
  _sg_down
}

# THE JOIN TAKES THE SESSION THE ORCHESTRATOR'S RECEIPT NAMES. Two sessions carry the
# label widget-orch (a Rex restart can list one label twice); the receipt names the
# second, and a product agent joins that one. With no receipt, the label is the proof.
test_rex_product_agent_joins_the_session_its_orchestrators_receipt_names() {
  _sg_setup
  local S1 S2 ls
  S1="$("$CEL_REX_BIN" new widget-orch --cwd "$RT" -- sleep 300 | jq -r '.session_id')"
  S2="$("$CEL_REX_BIN" new widget-orch --cwd "$RT" -- sleep 300 | jq -r '.session_id')"
  ls="$("$CEL_REX_BIN" ls --json)"
  jq -n --arg s "$S2" --arg ws "$WS" '{name: "widget-orch", workspace: $ws, rex_session: $s, rex_block: "block:x"}' > "$CEL_REX_STATE/widget-orch.json"
  _rex_product_join alpha widget "$ls"
  assert_eq "$_REX_PJ_SESSION" "$S2" || { echo "joined $_REX_PJ_SESSION, not the receipt's $S2 (first label match was $S1)"; _sg_down; return 1; }
  rm -f "$CEL_REX_STATE/widget-orch.json"
  _rex_product_join alpha widget "$ls"
  assert_eq "$_REX_PJ_SESSION" "$S1" || { echo "with no receipt joined $_REX_PJ_SESSION, not the first label match $S1"; _sg_down; return 1; }
  _sg_down
}

# A DRY RUN OF A PRODUCT AGENT SHOWS ITS LAUNCH LINE WHEN REX IS SILENT: the join cannot
# be known without Rex, so the line is the new-session one, and the note says why. The
# dry run used to print the note alone.
test_rex_product_dry_run_shows_its_launch_line_when_rex_is_silent() {
  _sg_setup
  printf '#!/bin/sh\necho "no Rex server answers" >&2\nexit 1\n' > "$RT/bin/silent-rex"
  chmod +x "$RT/bin/silent-rex"
  local out
  out="$(CEL_REX_BIN="$RT/bin/silent-rex" _REX_PRODUCT=widget wsdir="$WS" \
    rex_launch_plan widget-orch "$WS/repos/widget" "widget solo" "env CEL_ROLE=solo" 2>&1)" || true
  assert_contains "$out" "rex new widget --window widget-orch --cwd $WS/repos/widget" \
    || { echo "the dry run showed no launch line: $out"; _sg_down; return 1; }
  assert_contains "$out" "no Rex server answers" || { echo "the note lost Rex's reason: $out"; _sg_down; return 1; }
  _sg_down
}

# ANOTHER WORKSPACE'S ORCHESTRATOR IS NEVER JOINED. Receipts are keyed by the agent's name
# alone, so beta's widget-orch receipt is the only widget-orch receipt on the box, and its
# session is labelled widget-orch. alpha's reviewer, with no record and no orchestrator of
# its own, opens alpha's product session: it neither follows beta's receipt nor falls back
# to the label past it.
test_rex_product_agent_never_joins_another_workspaces_orchestrator_session() {
  _sg_setup
  local B out
  mkdir -p "$RT/other-ws" && printf 'name: beta\n' > "$RT/other-ws/workspace.yaml"
  ( env_role=solo wsdir="$RT/other-ws" _rex_launch widget-orch omp "$WS/repos/widget" "widget solo" "env CEL_ROLE=solo" ) >/dev/null 2>&1 \
    || { echo "fixture: beta's orchestrator did not start"; _sg_down; return 1; }
  B="$(_sg_field widget-orch .rex_session)"
  assert_eq "$(jq -r --arg s "$B" '.sessions[] | select(.session_id == $s) | .label' "$FAKE_REX_DIR/state.json")" widget-orch || { _sg_down; return 1; }
  out="$(_sg_reviewer)" || { echo "$out"; _sg_down; return 1; }
  [ "$(_sg_field widget-pr-7-review .rex_session)" != "$B" ] || { echo "alpha's reviewer joined beta's orchestrator session"; _sg_down; return 1; }
  assert_eq "$(_sg_windows "$B")" "widget solo" || { echo "beta's session gained a window: $(_sg_windows "$B" | tr '\n' ' ')"; _sg_down; return 1; }
  assert_eq "$(_sg_sessions)" 2 || { _sg_down; return 1; }
  _sg_down
}

# EVERY WINDOW A PRODUCT AGENT GETS IS NAMED FOR IT: an orchestrator, a lead and a lane,
# each on every launch path - its first launch (a new product session), a launch into the
# recorded product session, a launch into its orchestrator's <product>-orch session, and a
# relaunch in place of a window opened before windows were named for their agents (its old
# label, "widget solo"). Regroup's rename: tests/rex-regroup.test.sh.
test_rex_product_agents_windows_are_named_for_them_on_every_launch_path() {
  local spec name role old path cwd replace out S W
  for spec in "widget-orch|solo|widget solo" "widget-lead|lead|widget lead" "widget-docs|solo|widget/docs solo"; do
    IFS='|' read -r name role old <<<"$spec"
    for path in new recorded orchestrator in_place; do
      [ "$path:$name" != orchestrator:widget-orch ] || continue
      _sg_setup
      cwd="$WS/repos/widget"; replace=""
      case "$path" in
        recorded) _sg_reviewer >/dev/null || { echo "$name/$path: fixture: no product session"; _sg_down; return 1; } ;;
        orchestrator) ( env_role=solo wsdir="$WS" _rex_launch widget-orch omp "$cwd" "widget solo" "env CEL_ROLE=solo" ) >/dev/null 2>&1 \
          || { echo "$name/$path: fixture: no orchestrator"; _sg_down; return 1; } ;;
        in_place)
          ( env_role="$role" wsdir="$WS" _rex_launch "$name" omp "$cwd" "$old" "env CEL_ROLE=$role" ) >/dev/null 2>&1 \
            || { echo "$name/$path: fixture: no old window"; _sg_down; return 1; }
          replace="$(_sg_field "$name" .pane_id)" ;;
      esac
      out="$( (env_role="$role" wsdir="$WS" _REX_PRODUCT=widget _REX_REPLACE="$replace" \
          _rex_launch "$name" omp "$cwd" "$old" "env CEL_ROLE=$role") 2>&1 )" || { echo "$name/$path: $out"; _sg_down; return 1; }
      S="$(_sg_field "$name" .rex_session)"; W="$(_sg_field "$name" .rex_window)"
      assert_eq "$(jq -r --arg s "$S" --arg w "$W" '.sessions[] | select(.session_id == $s) | .windows[] | select(.window_id == $w) | .label' "$FAKE_REX_DIR/state.json")" "$name" \
        || { echo "$name/$path: windows of its session: $(_sg_windows "$S" | tr '\n' '|')"; _sg_down; return 1; }
      assert_eq "$(_sg_sessions)" 1 || { echo "$name/$path opened a second session"; _sg_down; return 1; }
      _sg_down
    done
  done
}

# A DRY RUN OF AN IN-PLACE RELAUNCH SAYS THE WINDOW TAKES THE AGENT'S NAME: the rename is
# in the line it prints, after the split and the close of the old terminal.
test_rex_product_in_place_dry_run_names_its_window_for_the_agent() {
  _sg_setup
  ( env_role=lead wsdir="$WS" _rex_launch widget-lead omp "$WS/repos/widget" "widget lead" "env CEL_ROLE=lead" ) >/dev/null 2>&1 \
    || { _sg_down; return 1; }
  local S W out
  S="$(_sg_field widget-lead .rex_session)"; W="$(_sg_field widget-lead .rex_window)"
  out="$(_REX_PRODUCT=widget wsdir="$WS" rex_launch_plan widget-lead "$WS/repos/widget" "widget lead" "env CEL_ROLE=lead" "$(_sg_field widget-lead .pane_id)" 2>&1)" \
    || { echo "$out"; _sg_down; return 1; }
  assert_contains "$out" "; rex window rename $W widget-lead -s $S" || { echo "$out"; _sg_down; return 1; }
  assert_eq "$(_sg_windows "$S")" "widget lead" || { echo 'the dry run renamed the window'; _sg_down; return 1; }
  _sg_down
}

# A REX THAT CANNOT BE RUN AT ALL IS NAMED AS SUCH. With no rex binary where the launch
# looks, a product agent's dry run still prints the line it would run, then the reason in
# the shell's own words - not "Rex did not answer", which reads as a server that was asked
# and kept silent. The launch itself refuses before anything opens, naming the missing rex.
test_rex_product_dry_run_and_launch_with_no_rex_binary_say_why() {
  _sg_setup
  local out rc=0
  out="$(CEL_REX_BIN="$RT/bin/no-such-rex" _REX_PRODUCT=widget wsdir="$WS" \
    rex_launch_plan widget-lead "$WS/repos/widget" widget "env CEL_ROLE=lead" 2>&1)" || true
  assert_contains "$out" "rex new widget --window widget-lead --cwd $WS/repos/widget" || { echo "$out"; _sg_down; return 1; }
  assert_contains "$out" "$RT/bin/no-such-rex: No such file or directory" || { echo "$out"; _sg_down; return 1; }
  out="$( (CEL_REX_BIN="$RT/bin/no-such-rex" env_role=lead wsdir="$WS" _REX_PRODUCT=widget \
      _rex_launch widget-lead omp "$WS/repos/widget" widget "env CEL_ROLE=lead") 2>&1 )" || rc=$?
  [ "$rc" != 0 ] || { echo "launched with no rex: $out"; _sg_down; return 1; }
  assert_contains "$out" 'rex is not on PATH' || { echo "$out"; _sg_down; return 1; }
  [ ! -e "$CEL_REX_STATE/widget-lead.json.pending" ] || { echo 'a pending marker was left'; _sg_down; return 1; }
  _sg_down
}
