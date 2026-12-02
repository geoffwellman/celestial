# shellcheck shell=bash
# AN AGENT IN A SANDBOX, FROM `cel run` (docs/sandboxes.md "Agents"): the
# product agent's runtime runs in a `fake` sandbox, a stand-in Rex opens its
# window (which runs `cel sandbox attach`), and a stand-in tmux plays the
# sandbox's terminal multiplexer. Docker is kept out of reach.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_srun_setup() {
  rt_fixture_install || return 1
  RT="$(mktemp -d)"
  export CEL_REX_STATE="$RT/state" CEL_REX_BIN="$RT/bin/rex" CEL_MANIFEST="$RT/agents.yaml" CEL_MANIFEST_CACHE="$RT/cache"
  export CEL_SANDBOX_FAKE_DIR="$RT/fake" DOCKER_HOST="unix://$RT/no-docker.sock" CEL_INBOX_DIR="$RT/inbox"
  export TMUX_FAKE_DIR="$RT/tmux"
  mkdir -p "$RT/bin" "$RT/ws/repos" "$CEL_REX_STATE" "$TMUX_FAKE_DIR"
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
repos:
  - name: widget
    url: git@github.com:acme/widget.git
policy: { merge: self, pr: required }
YAML
  git init -q -b main "$RT/ws/repos/widget" && printf 'one\n' > "$RT/ws/repos/widget/README" \
    && git -C "$RT/ws/repos/widget" add README && git -C "$RT/ws/repos/widget" commit -qm one || return 1
  # Rex: the window runs its private launch script in the background.
  cat > "$RT/bin/rex" <<'SH'
#!/bin/bash
case "$1" in
  new)
    shift; cwd=""
    while [ "$1" != -- ]; do
      if [ "$1" = --cwd ]; then cwd="$2"; shift 2; else shift; fi
    done; shift
    (cd "$cwd" && exec "$@") >/dev/null 2>&1 </dev/null &
    printf '{"session_id":"session:test","initial_windows":[{"block_ids":["block:test"]}]}' ;;
  *) exit 1 ;;
esac
SH
  # tmux in the sandbox: `new-session` runs its command in the background and
  # marks the session up; `attach-session` is a terminal that stays.
  cat > "$RT/bin/tmux" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$TMUX_FAKE_DIR/tmux.log"
case "$1" in
  new-session)
    while [ $# -gt 0 ] && [ "$1" != bash ]; do shift; done
    touch "$TMUX_FAKE_DIR/agent"
    ( "$@" ) >/dev/null 2>&1 </dev/null &
    ;;
  has-session) [ -f "$TMUX_FAKE_DIR/agent" ] ;;
  attach-session) exec sleep 300 ;;
  *) exit 1 ;;
esac
SH
  cat > "$RT/bin/herdr" <<'SH'
#!/bin/bash
[ "$*" = 'agent list' ] || { echo 'unexpected Herdr action' >&2; exit 1; }
printf '{"result":{"agents":[]}}'
SH
  # The runtime inside: says where it runs and as whom, then stays.
  cat > "$RT/bin/runtime" <<'SH'
#!/bin/bash
printf '%s\n' "$$" >> "$TMUX_FAKE_DIR/runtime.pids"
printf '%s\n' "$CEL_ROLE" "$CEL_INBOX_ME" "$PWD" "$ANTHROPIC_BASE_URL" > "$TMUX_FAKE_DIR/observed"
printf '%s\n' "$@" > "$TMUX_FAKE_DIR/args"
exec sleep 300
SH
  chmod +x "$RT/bin/"*
  SRUN_OLD_PATH="$PATH"; export PATH="$RT/bin:$PATH"
}

_srun_down() {
  local f p
  for f in "$CEL_REX_STATE"/*.json; do
    [ -f "$f" ] && _rex_live "$f" && kill "$(jq -r .pid "$f")" 2>/dev/null
  done
  if [ -f "$TMUX_FAKE_DIR/runtime.pids" ]; then
    while read -r p; do kill "$p" 2>/dev/null; done < "$TMUX_FAKE_DIR/runtime.pids"
  fi
  export PATH="$SRUN_OLD_PATH"
  unset CEL_REX_STATE CEL_REX_BIN CEL_MANIFEST CEL_MANIFEST_CACHE CEL_SANDBOX_FAKE_DIR TMUX_FAKE_DIR
  rm -rf "$RT"
}

_srun() { (cd "$RT/ws" && cmd_run orchestrator --repo widget --sandbox fake --sandbox-models m1 "$@" 2>&1); }
_sbx_count() { "$CEL_ROOT/bin/cel" sandbox list --all | jq 'length'; }
_until() { local i; for i in $(seq 1 100); do eval "$1" && return 0; sleep 0.1; done; echo "never happened: $1"; return 1; }

test_sandbox_run_starts_the_agent_in_a_sandbox_behind_a_rex_window() {
  _srun_setup || return 1
  local out id rec root
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  assert_contains "$out" "Sandbox: $id (fake)" || { _srun_down; return 1; }
  rec="$CEL_REX_STATE/widget-orch.json"
  assert_eq "$(jq -r .sandbox "$rec")" "$id" || { _srun_down; return 1; }
  # The window is `cel sandbox attach`, which sits in the agent's tmux session.
  _until "grep -q '^attach-session -t agent' '$TMUX_FAKE_DIR/tmux.log'" || { _srun_down; return 1; }
  root="$RT/fake/fake-$id/root/cel"
  # cel-agent is its `cel`; the checkout is there on its branch; the token is the runtime's alone.
  cmp -s "$root/bin/cel" "$XDG_DATA_HOME/cel/bin/current/cel-agent" || { echo "bin/cel is not the host's cel-agent"; _srun_down; return 1; }
  assert_eq "$(git -C "$root/work" branch --show-current) $(cat "$root/work/README")" "main one" || { _srun_down; return 1; }
  assert_eq "$(stat -c %a "$root/state/model.env")" 600 || { _srun_down; return 1; }
  grep -q '^ANTHROPIC_AUTH_TOKEN=celsbx_' "$root/state/model.env" || { echo "no capped token"; _srun_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox status "$id" \
    | jq -e '.agent == "widget-orch" and .owner == "widget-orch" and .workspace == "alpha" and .caps.models == ["m1"]' >/dev/null \
    || { echo "receipt:"; "$CEL_ROOT/bin/cel" sandbox status "$id"; _srun_down; return 1; }
  # The runtime runs inside, in the checkout, as the agent, through the tunnel.
  _until "[ -s '$TMUX_FAKE_DIR/observed' ]" || { _srun_down; return 1; }
  assert_eq "$(cat "$TMUX_FAKE_DIR/observed")" "$(printf 'solo\nwidget-orch\n%s\nhttp://127.0.0.1:8318' "$root/work")" || { _srun_down; return 1; }
  # Its role file came in with it: the argument names the sandbox's copy.
  grep -q -- '--append-system-prompt' "$TMUX_FAKE_DIR/args" || { _srun_down; return 1; }
  assert_contains "$(cat "$TMUX_FAKE_DIR/args")" "$root/state/args/" || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_reconnect_reuses_the_sandbox_and_never_makes_a_second() {
  _srun_setup || return 1
  local out id rec pid
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  # While its window is up, a second start is refused, not doubled.
  out="$(_srun)" && { echo "a second launch was admitted"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  # The window goes (a dropped client, a Rex restart): the same line reconnects.
  pid="$(jq -r .pid "$rec")"; kill "$pid"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "Sandbox: $id (fake)" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { echo "a second sandbox was made"; _srun_down; return 1; }
  assert_eq "$(jq -r .sandbox "$rec")" "$id" || { _srun_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUX_FAKE_DIR/tmux.log")" 1 || { echo "the running agent was started again"; _srun_down; return 1; }
  # The sandbox stopped meanwhile and its agent ended: resumed, the agent started again, still one sandbox.
  pid="$(jq -r .pid "$rec")"; kill "$pid"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox stop "$id" >/dev/null || { _srun_down; return 1; }
  rm -f "$TMUX_FAKE_DIR/agent"
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" running || { _srun_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUX_FAKE_DIR/tmux.log")" 2 || { _srun_down; return 1; }
  # Its Rex relaunch line says --sandbox, so a restore reconnects too.
  jq -e '.relaunch | index("--sandbox") != null' "$rec" >/dev/null || { echo "the relaunch line lost --sandbox"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_refuses_what_a_sandbox_agent_cannot_be() {
  _srun_setup || return 1
  local out rc
  rc=0; out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --sandbox fake 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _srun_down; return 1; }
  assert_contains "$out" "--sandbox-models" || { _srun_down; return 1; }
  rc=0; out="$(cd "$RT/ws" && cmd_run reviewer --repo widget --pr 1 --sandbox fake --sandbox-models m1 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _srun_down; return 1; }
  assert_contains "$out" "only a product's agent or root" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_refuses_a_host_file_the_launch_did_not_write() {
  _srun_setup || return 1
  local out rc=0
  printf '{"secret":"host"}\n' >"$RT/mcp.json"
  out="$(cd "$RT/ws" && _run_sandbox_up fake widget-orch alpha widget-orch "$RT/ws/repos/widget" omp solo m1 10 10 10 widget-orch \
    "$RT/ws/.cel/role-x.md" --mcp-config "$RT/mcp.json" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _srun_down; return 1; }
  assert_contains "$out" "name a host file, $RT/mcp.json" || { _srun_down; return 1; }
  rc=0; out="$(cd "$RT/ws" && _run_sandbox_up fake widget-orch alpha widget-orch "$RT/ws/repos/widget" omp solo m1 10 10 10 widget-orch \
    "" "--settings=$RT/mcp.json" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { echo "a sandbox was made anyway"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_two_at_once_make_one_sandbox() {
  _srun_setup || return 1
  ( _srun >"$RT/one.out" ) & local a=$!
  ( _srun >"$RT/two.out" ) & local b=$!
  wait "$a" || true; wait "$b" || true
  assert_eq "$(_sbx_count)" 1 || { cat "$RT/one.out" "$RT/two.out"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_reconnect_puts_the_current_cel_agent_back() {
  _srun_setup || return 1
  local out id rec
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  kill "$(jq -r .pid "$rec")"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  printf '#!/bin/sh\necho stale\n' >"$RT/fake/fake-$id/root/cel/bin/cel"
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  cmp -s "$RT/fake/fake-$id/root/cel/bin/cel" "$XDG_DATA_HOME/cel/bin/current/cel-agent" \
    || { echo "the stale cel-agent stayed"; _srun_down; return 1; }
  _srun_down
}
