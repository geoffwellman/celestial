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

# What a host launch would use goes in with it: a runtime config, the
# workspace's skills folder (its links followed), a --flag=path value; each
# copy is logged and the arguments name the sandbox's copies.
test_sandbox_run_carries_in_the_files_and_folders_a_host_launch_uses() {
  _srun_setup || return 1
  local id root
  printf '{"mcp":"host"}\n' >"$RT/mcp.json"
  mkdir -p "$RT/ws/.cel/skills/skills/demo" "$RT/vendored"
  printf 'the demo skill\n' >"$RT/vendored/SKILL.md"
  ln -s "$RT/vendored/SKILL.md" "$RT/ws/.cel/skills/skills/demo/SKILL.md"
  id="$(cd "$RT/ws" && _run_sandbox_up fake widget-orch alpha widget-orch "$RT/ws/repos/widget" omp solo m1 10 10 10 \
    --mcp-config "$RT/mcp.json" --add-dir "$RT/ws/.cel/skills" "--settings=$RT/mcp.json" 2>"$RT/err")" \
    || { cat "$RT/err"; _srun_down; return 1; }
  root="$RT/fake/fake-$id/root/cel"
  cmp -s "$root/state/args/1-mcp.json" "$RT/mcp.json" || { echo "the config did not go in"; _srun_down; return 1; }
  assert_eq "$(cat "$root/state/args/3-skills/skills/demo/SKILL.md")" "the demo skill" || { _srun_down; return 1; }
  [ ! -L "$root/state/args/3-skills/skills/demo/SKILL.md" ] || { echo "a host link went in, not its file"; _srun_down; return 1; }
  cmp -s "$root/state/args/4-mcp.json" "$RT/mcp.json" || { _srun_down; return 1; }
  assert_contains "$(cat "$root/state/launch.sh")" '--add-dir "$CEL_ROOT"/state/args/3-skills' || { _srun_down; return 1; }
  assert_contains "$(cat "$root/state/launch.sh")" '--settings="$CEL_ROOT"/state/args/4-mcp.json' || { cat "$root/state/launch.sh"; _srun_down; return 1; }
  assert_contains "$(cat "$RT/err")" "copied $RT/ws/.cel/skills into sandbox $id" || { _srun_down; return 1; }
  assert_eq "$(grep -c '^  cel run --sandbox: copied ' "$RT/err")" 3 || { cat "$RT/err"; _srun_down; return 1; }
  _srun_down
}

# Keys stay on the host: an argument naming any credential store - the
# gateway key, a workspace's env.local, an agent runtime's login, a cloud or
# registry login, a package registry token - or a folder that holds or leads
# to one refuses the launch before anything is made. Anything else goes in.
test_sandbox_run_refuses_only_what_would_carry_the_hosts_keys() {
  _srun_setup || return 1
  local out rc a h="$RT/home" f
  mkdir -p "$XDG_DATA_HOME/cel/gateway" "$RT/leaky"
  printf 'gw-secret\n' >"$XDG_DATA_HOME/cel/gateway/api-key"
  printf 'LINEAR_API_KEY=x\n' >"$RT/ws/env.local"
  ln -s "$XDG_DATA_HOME/cel/gateway/api-key" "$RT/leaky/key"
  # A home of the test's own, with one secret in each store.
  for f in .claude/.credentials.json .claude/settings.json .pi/agent/auth.json .codex/auth.json .aws/credentials \
    .config/gcloud/credentials.db .docker/config.json .config/op/config .kube/config .npmrc .pypirc; do
    mkdir -p "$h/$(dirname "$f")" && printf 'secret\n' >"$h/$f"
  done
  for a in "--settings=$XDG_DATA_HOME/cel/gateway/api-key" "$RT/ws/env.local" "$RT/leaky" \
    "$h/.claude/.credentials.json" "--auth=$h/.pi/agent/auth.json" "$h/.codex" "$h/.aws/credentials" \
    "$h/.config/gcloud" "$h/.docker" "$h/.config/op/config" "$h/.kube/config" "$h/.npmrc" "--rc=$h/.pypirc"; do
    rc=0; out="$(cd "$RT/ws" && HOME="$h" _run_sandbox_up fake widget-orch alpha widget-orch "$RT/ws/repos/widget" omp solo m1 10 10 10 \
      --add-dir "$a" 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "$a was let in"; rm -rf "$XDG_DATA_HOME/cel/gateway"; _srun_down; return 1; }
    assert_contains "$out" "keys stay on the host" || { rm -rf "$XDG_DATA_HOME/cel/gateway"; _srun_down; return 1; }
  done
  rm -rf "$XDG_DATA_HOME/cel/gateway"
  assert_eq "$(_sbx_count)" 0 || { echo "a sandbox was made anyway"; _srun_down; return 1; }
  # A runtime's settings beside its login are not a key: they go in.
  out="$(cd "$RT/ws" && HOME="$h" _run_sandbox_up fake widget-orch alpha widget-orch "$RT/ws/repos/widget" omp solo m1 10 10 10 \
    --settings "$h/.claude/settings.json" 2>&1)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "copied $h/.claude/settings.json" || { _srun_down; return 1; }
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
