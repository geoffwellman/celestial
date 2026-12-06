# shellcheck shell=bash
# AN AGENT IN A SANDBOX, FROM `cel agent start` (docs/sandboxes.md "Agents"): the
# product agent's runtime runs in a `fake` sandbox, a stand-in Rex opens its
# window (which runs `cel sandbox attach`), and a stand-in tmux plays the
# sandbox's terminal multiplexer. Docker is kept out of reach.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_srun_setup() { # [runtime: omp (default), pi or claude - each the recorder below]
  local rt="${1:-omp}"
  rt_fixture_install || return 1
  RT="$(mktemp -d)"
  export CEL_REX_STATE="$RT/state" CEL_REX_BIN="$RT/bin/rex" CEL_MANIFEST="$RT/agents.yaml" CEL_MANIFEST_CACHE="$RT/cache"
  export CEL_SANDBOX_FAKE_DIR="$RT/fake" DOCKER_HOST="unix://$RT/no-docker.sock" CEL_INBOX_DIR="$RT/inbox"
  # What the stand-in Rex and tmux start in the background, by its pid: the
  # teardown ends each before $RT goes (_srun_down).
  export TMUX_FAKE_DIR="$RT/tmux" SRUN_STARTED="$RT/started"
  mkdir -p "$RT/bin" "$RT/ws/repos" "$CEL_REX_STATE" "$TMUX_FAKE_DIR"
  cat > "$CEL_MANIFEST" <<YAML
agents:
  omp:
    bin: "$RT/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    model_flag: --model
    resume: { flag: --resume, value: path }
  pi:
    bin: "$RT/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    model_flag: --model
    guard_hook: { flag: --extension, file: tools/hooks/orchestrator-guard.omp.ts }
    inbox_hook: { flag: --extension, file: tools/hooks/inbox.omp.ts }
  claude:
    bin: "$RT/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    model_flag: --model
    launch_args: ["--dangerously-skip-permissions", "--settings", '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"bash \$CEL_ROOT/tools/hooks/inbox-stop.sh"}]}]}}']
YAML
  cat > "$RT/ws/workspace.yaml" <<YAML
name: alpha
runtime: { orchestrator: $rt, worker: $rt }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
policy: { merge: self, pr: required }
YAML
  git init -q -b main "$RT/ws/repos/widget" && printf 'one\n' > "$RT/ws/repos/widget/README" \
    && git -C "$RT/ws/repos/widget" add README && git -C "$RT/ws/repos/widget" commit -qm one || return 1
  # Rex: the window runs its private launch script in the background, in a
  # session of its own as a terminal is, recorded before `new` returns. It
  # keeps no sessions, so a relaunch's session check (`ls`) finds the earlier
  # one gone and opens a new session; coming back into a session that is
  # still there is tests/rex-restart.test.sh's.
  cat > "$RT/bin/rex" <<'SH'
#!/bin/bash
case "$1" in
  new)
    shift; cwd=""
    while [ "$1" != -- ]; do
      if [ "$1" = --cwd ]; then cwd="$2"; shift 2; else shift; fi
    done; shift
    (cd "$cwd" && exec setsid "$@") >/dev/null 2>&1 </dev/null &
    printf '%s\n' "$!" >> "$SRUN_STARTED"
    printf '{"session_id":"session:test","initial_windows":[{"block_ids":["block:test"]}]}' ;;
  ls) printf '{"sessions":[]}' ;;
  *) exit 1 ;;
esac
SH
  # tmux in the sandbox: `new-session` runs its command in the background, in
  # a session of its own as tmux's panes are, recorded before it returns, and
  # marks the session up; `kill-session` ends that session; `attach-session`
  # is a terminal that stays.
  cat > "$RT/bin/tmux" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$TMUX_FAKE_DIR/tmux.log"
case "$1" in
  new-session)
    while [ $# -gt 0 ] && [ "$1" != bash ]; do shift; done
    touch "$TMUX_FAKE_DIR/agent"
    setsid "$@" >/dev/null 2>&1 </dev/null &
    printf '%s\n' "$!" > "$TMUX_FAKE_DIR/session"
    printf '%s\n' "$!" >> "$SRUN_STARTED"
    ;;
  has-session) [ -f "$TMUX_FAKE_DIR/agent" ] ;;
  kill-session)
    rm -f "$TMUX_FAKE_DIR/agent"
    s="$(cat "$TMUX_FAKE_DIR/session" 2>/dev/null)"
    [ -z "$s" ] || kill -- "-$s" "$s" 2>/dev/null
    : > "$TMUX_FAKE_DIR/runtime.pids" ;;
  attach-session) printf '%s\n' "${TERMINFO:-}" "${TERM:-}" > "$TMUX_FAKE_DIR/attach.env"; exec sleep 300 ;;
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
printf '%s\n' "TERMINFO=${TERMINFO:-}" "TERM=${TERM:-}" "PI_CODING_AGENT_DIR=${PI_CODING_AGENT_DIR:-}" \
  "ANTHROPIC_AUTH_TOKEN=${ANTHROPIC_AUTH_TOKEN:-}" "CEL_IN_SANDBOX=${CEL_IN_SANDBOX:-}" \
  "CEL_AGENT_PID=${CEL_AGENT_PID:-}" "PID=$$" > "$TMUX_FAKE_DIR/env"
exec sleep 300
SH
  chmod +x "$RT/bin/"*
  SRUN_OLD_PATH="$PATH"; export PATH="$RT/bin:$PATH"
}

# THE TEARDOWN ENDS WHAT THE STAND-INS STARTED, AND WAITS FOR IT, BEFORE $RT
# GOES. A Rex window and a tmux session run on in the background once `cel
# run` returns, and write into $RT (tmux.log, attach.env, the runtime's
# files) whenever the box gets to them: on a busy one, after the test is
# done. Removing $RT under such a writer fails ("Directory not empty"), and
# a runtime that had not yet written its pid was never stopped at all. So
# each one's pid is recorded before the launch returns (SRUN_STARTED), and
# each is signalled - its session, and its pid, for a leader that has not
# yet made the session - until nothing of it is running.
_srun_down() {
  local p rc=0
  if [ -f "$SRUN_STARTED" ]; then
    while read -r p; do _srun_end "$p" || rc=1; done < "$SRUN_STARTED"
  fi
  export PATH="$SRUN_OLD_PATH"
  unset CEL_REX_STATE CEL_REX_BIN CEL_MANIFEST CEL_MANIFEST_CACHE CEL_SANDBOX_FAKE_DIR TMUX_FAKE_DIR SRUN_STARTED
  [ -z "${SRUN_OLD_TERM+x}" ] || { export TERM="$SRUN_OLD_TERM"; unset TERMINFO SRUN_OLD_TERM; }
  rm -rf "$RT" && return "$rc"
}
_srun_end() { # <leader pid>
  local i
  for i in $(seq 1 500); do
    _srun_running "$1" || return 0
    kill -TERM -- "-$1" "$1" 2>/dev/null
    sleep 0.02
  done
  echo "what the stand-ins started as $1 did not end"; return 1
}
_srun_running() { # <leader pid> - it, or anything in its process group, is running (a zombie is not)
  ps -eo pid=,pgid=,stat= | awk -v p="$1" '($1 == p || $2 == p) && $3 !~ /^[ZX]/ { f = 1 } END { exit !f }'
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

test_sandbox_run_reconnect_raises_caps_never_lowers_them_and_keeps_the_token() {
  _srun_setup || return 1
  local out id rec sha
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  # An agent's caps: 100M tokens and 100k requests a day.
  "$CEL_ROOT/bin/cel" sandbox status "$id" | jq -e '.caps.max_tokens == 100000000 and .caps.max_requests == 100000 and .caps.window_secs == 86400' >/dev/null \
    || { "$CEL_ROOT/bin/cel" sandbox status "$id" | jq .caps; _srun_down; return 1; }
  sha="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .token_sha256)"
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  out="$(_srun --sandbox-max-tokens 300000000)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "sandbox $id caps raised: max_tokens 100000000 -> 300000000" || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .caps.max_tokens)" 300000000 || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  out="$(_srun --sandbox-max-tokens 5 --sandbox-max-requests 3)" || { echo "$out"; _srun_down; return 1; }
  case "$out" in *"caps raised"*) echo "a lower line said it raised: $out"; _srun_down; return 1 ;; esac
  "$CEL_ROOT/bin/cel" sandbox status "$id" | jq -e '.caps.max_tokens == 300000000 and .caps.max_requests == 100000' >/dev/null \
    || { echo "a lower line lowered the caps"; _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .token_sha256)" "$sha" || { echo "the token changed"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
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
  assert_contains "$out" "only a product's agent runs in a sandbox" || { _srun_down; return 1; }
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
  assert_eq "$(grep -c '^  cel agent start --sandbox: copied ' "$RT/err")" 3 || { cat "$RT/err"; _srun_down; return 1; }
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

# A launch from a shell without XDG_DATA_HOME (a login shell, Rex's relaunch)
# finds the host's cel-agent under $HOME/.local/share, under `set -u` too.
test_sandbox_run_reconnect_without_xdg_data_home() {
  _srun_setup || return 1
  local out id rec data="$XDG_DATA_HOME"
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  kill "$(jq -r .pid "$rec")"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  printf '#!/bin/sh\necho stale\n' >"$RT/fake/fake-$id/root/cel/bin/cel"
  # The same data folder, reached as $HOME/.local/share.
  mkdir -p "$RT/home/.local" && ln -s "$data" "$RT/home/.local/share"
  out="$(HOME="$RT/home" XDG_DATA_HOME="" bash -c 'set -u; unset XDG_DATA_HOME; cd "$1/ws" && source "$2/lib/common.sh" && source "$2/lib/run.sh" \
    && cmd_run orchestrator --repo widget --sandbox fake --sandbox-models m1' _ "$RT" "$CEL_ROOT" 2>&1)" \
    || { echo "$out"; _srun_down; return 1; }
  case "$out" in *"unbound variable"*) echo "$out"; _srun_down; return 1 ;; esac
  cmp -s "$RT/fake/fake-$id/root/cel/bin/cel" "$data/cel/bin/current/cel-agent" \
    || { echo "the stale cel-agent stayed: $out"; _srun_down; return 1; }
  _srun_down
}

# A host terminal the image has never heard of (as Rex's `xterm-rex` is):
# its entry compiled here only, under this test's own TERMINFO.
_srun_odd_term() {
  command -v tic >/dev/null && command -v infocmp >/dev/null || { echo "no tic/infocmp on this host"; return 1; }
  printf 'celtest-term|a terminal only this test knows,\n\tuse=xterm-256color,\n' > "$RT/celtest.src"
  tic -x -o "$RT/terminfo" "$RT/celtest.src" || return 1
  SRUN_OLD_TERM="${TERM:-}"
  export TERMINFO="$RT/terminfo" TERM=celtest-term
}

test_sandbox_run_a_pi_agent_gets_no_host_hook_the_proxys_model_and_its_terminal() {
  _srun_setup pi || return 1
  _srun_odd_term || { _srun_down; return 1; }
  local out id root tok
  out="$(_srun --sandbox-models claude-opus-5-5,m1 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  # No host hook or extension: they are host code. What was left out is
  # said. The one extension is the sandbox's own inbox wake, which cel-agent
  # wrote there - the host's file, byte for byte.
  assert_eq "$(grep -c -x -- '--extension' "$TMUX_FAKE_DIR/args")" 1 || { cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  assert_eq "$(grep -A1 -x -- '--extension' "$TMUX_FAKE_DIR/args" | tail -1)" "$root/state/hooks/inbox.omp.ts" || { _srun_down; return 1; }
  cmp -s "$root/state/hooks/inbox.omp.ts" "$CEL_ROOT/tools/hooks/inbox.omp.ts" || { echo "the in-sandbox hook is not the host's file"; _srun_down; return 1; }
  grep -qx 'CEL_IN_SANDBOX=1' "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  ! grep -q 'tools/hooks' "$TMUX_FAKE_DIR/args" || { echo "a host hook went in"; _srun_down; return 1; }
  assert_contains "$out" "not passed in: --extension $CEL_ROOT/tools/hooks/inbox.omp.ts" || { _srun_down; return 1; }
  assert_contains "$out" "not passed in: --extension $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" || { _srun_down; return 1; }
  # The model as the proxy serves it, through a provider pi is given inside.
  grep -qx -- '--model' "$TMUX_FAKE_DIR/args" && grep -qx 'cel-proxy/claude-opus-5-5' "$TMUX_FAKE_DIR/args" \
    || { echo "model args:"; cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  ! grep -q 'ompgw' "$TMUX_FAKE_DIR/args" || { echo "the host gateway's provider went in"; _srun_down; return 1; }
  grep -qx "PI_CODING_AGENT_DIR=$root/state/pi" "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  jq -e '.providers["cel-proxy"] | .baseUrl == "http://127.0.0.1:8318" and .api == "anthropic-messages"
      and .apiKey == "$ANTHROPIC_AUTH_TOKEN" and .authHeader == true
      and ([.models[].id] | sort) == ["claude-opus-5-5", "m1"]' "$root/state/pi/models.json" >/dev/null \
    || { echo "models.json:"; cat "$root/state/pi/models.json"; _srun_down; return 1; }
  # The key it names is the capped token, which is on no argument.
  tok="$(sed -n 's/^ANTHROPIC_AUTH_TOKEN=//p' "$root/state/model.env")"
  [ -n "$tok" ] && grep -qx "ANTHROPIC_AUTH_TOKEN=$tok" "$TMUX_FAKE_DIR/env" || { echo "the runtime has not the capped token"; _srun_down; return 1; }
  ! grep -qF "$tok" "$TMUX_FAKE_DIR/args" "$root/state/launch.sh" "$root/state/pi/models.json" || { echo "the token is written out"; _srun_down; return 1; }
  # Its terminal resolves inside: the host's entry compiled into the sandbox,
  # for the runtime and for the window's tmux.
  grep -qx "TERMINFO=$root/state/terminfo" "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  TERMINFO="$root/state/terminfo" infocmp celtest-term >/dev/null || { echo "celtest-term does not resolve in the sandbox's terminfo"; _srun_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/attach.env' ]" || { _srun_down; return 1; }
  assert_eq "$(head -1 "$TMUX_FAKE_DIR/attach.env")" "$root/state/terminfo" || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_refuses_a_model_the_capped_token_cannot_use() {
  _srun_setup pi || return 1
  local out
  out="$(_srun --sandbox-models m1 --model ompgw-claude/claude-opus-5-5)" && { echo "launched with a model outside --sandbox-models"; _srun_down; return 1; }
  assert_contains "$out" "--sandbox-models (m1) does not name it" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_a_claude_agent_gets_its_in_sandbox_hooks_not_the_hosts_and_the_plain_model() {
  _srun_setup claude || return 1
  local out id root f settings
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  # The host's hook settings stay out; the one --settings is the sandbox's
  # own, which cel-agent wrote with the hooks it names - the host's files,
  # byte for byte.
  assert_contains "$out" "not passed in: --settings" || { _srun_down; return 1; }
  assert_eq "$(grep -c -x -- '--settings' "$TMUX_FAKE_DIR/args")" 1 || { cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  settings="$(grep -A1 -x -- '--settings' "$TMUX_FAKE_DIR/args" | tail -1)"
  assert_eq "$settings" "$root/state/hooks/claude-settings.json" || { _srun_down; return 1; }
  ! grep -q 'tools/hooks' "$TMUX_FAKE_DIR/args" "$settings" || { echo "a host hook went in"; _srun_down; return 1; }
  jq -e '[.hooks.SessionStart, .hooks.UserPromptSubmit, .hooks.Stop] | all(length > 0)' "$settings" >/dev/null \
    || { cat "$settings"; _srun_down; return 1; }
  for f in claude-idle-mail.py inbox-drain.sh inbox-stop.sh; do
    cmp -s "$root/state/hooks/$f" "$CEL_ROOT/tools/hooks/$f" || { echo "the in-sandbox $f is not the host's file"; _srun_down; return 1; }
  done
  grep -qx 'CEL_IN_SANDBOX=1' "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  # The hooks know the runtime by its pid: launch.sh's own, as it becomes it.
  assert_eq "$(sed -n 's/^CEL_AGENT_PID=//p' "$TMUX_FAKE_DIR/env")" "$(sed -n 's/^PID=//p' "$TMUX_FAKE_DIR/env")" \
    || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  grep -qx -- '--dangerously-skip-permissions' "$TMUX_FAKE_DIR/args" || { _srun_down; return 1; }
  grep -qx 'claude-opus-5-5' "$TMUX_FAKE_DIR/args" || { echo "model args:"; cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_resuming_a_stopped_sandbox_relaunches_with_the_current_launch_and_keeps_its_files() {
  _srun_setup pi || return 1
  local out id root rec p
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  rec="$CEL_REX_STATE/widget-orch.json"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  # As an older cel left it: a launch script of its own, things put in by
  # hand beside the checkout - then the window, the agent and the sandbox
  # stopped.
  printf '#!/bin/bash\necho old launch > "%s/old-ran"\nexec sleep 300\n' "$TMUX_FAKE_DIR" > "$root/state/launch.sh"
  rm -rf "$root/state/pi" "$root/state/terminfo"
  mkdir -p "$root/mail-review" && printf 'keep me\n' > "$root/mail-review/marker"
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$TMUX_FAKE_DIR/runtime.pids"
  : > "$TMUX_FAKE_DIR/runtime.pids"
  rm -f "$TMUX_FAKE_DIR/agent" "$TMUX_FAKE_DIR/env" "$TMUX_FAKE_DIR/args"
  "$CEL_ROOT/bin/cel" sandbox stop "$id" >/dev/null 2>"$RT/stop.err" || { echo "stop failed: $(cat "$RT/stop.err")"; _srun_down; return 1; }
  # The same line: the same sandbox, resumed, its agent started from the
  # launch this cel writes.
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" running || { _srun_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { cat "$TMUX_FAKE_DIR/tmux.log"; _srun_down; return 1; }
  [ ! -e "$TMUX_FAKE_DIR/old-ran" ] || { echo "the old launch script ran"; _srun_down; return 1; }
  grep -qx 'cel-proxy/claude-opus-5-5' "$TMUX_FAKE_DIR/args" || { echo "after the resume, the runtime got:"; cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  # Started again in the sandbox it ran in, it takes up its conversation.
  assert_eq "$(head -1 "$TMUX_FAKE_DIR/args")" --continue || { cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  [ -s "$root/state/pi/models.json" ] || { echo "no models config after the resume"; _srun_down; return 1; }
  assert_eq "$(cat "$root/mail-review/marker")" "keep me" || { _srun_down; return 1; }
  assert_eq "$(git -C "$root/work" branch --show-current)" main || { _srun_down; return 1; }
  _srun_down
}

# A sandbox its provider stopped on its own is the owner's to resume: the
# agent's line run again does not take it up, and says how it comes back.
test_sandbox_run_a_sandbox_its_provider_stopped_is_not_resumed_by_the_line() {
  _srun_setup pi || return 1
  local out id rec p m rc
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$TMUX_FAKE_DIR/runtime.pids"
  : > "$TMUX_FAKE_DIR/runtime.pids"
  m="$RT/fake/fake-$id/meta.json"
  jq '.state = "stopped"' "$m" >"$m.t" && mv "$m.t" "$m"
  rc=0; out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || rc=$?
  [ "$rc" != 0 ] || { echo "the line went on with a sandbox its provider stopped: $out"; _srun_down; return 1; }
  assert_contains "$out" "until the owner resumes it" || { _srun_down; return 1; }
  ! grep -q '^resume ' "$RT/fake/calls.log" || { echo "it was resumed"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  _srun_down
}

# A sandbox the owner stopped from his own shell is his to resume: the
# agent's line run again, --restart or not, refuses to take it up.
test_sandbox_run_an_owner_stop_is_not_undone_by_the_line_or_restart() {
  _srun_setup pi || return 1
  local out id rec p rc
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$TMUX_FAKE_DIR/runtime.pids"
  : > "$TMUX_FAKE_DIR/runtime.pids"
  env -u CEL_ROLE -u CEL_INBOX_ME -u CEL_SESSION_ID -u CEL_SANDBOX_ID -u CEL_AGENT_NAME -u CEL_AGENT_PID \
    -u CLAUDECODE -u OMPCODE -u PI_SESSION_ID -u CODEX_SANDBOX \
    script -qec "$CEL_ROOT/bin/cel sandbox stop $id" /dev/null </dev/null >"$RT/stop.out" 2>&1 \
    || { cat "$RT/stop.out"; _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .life.stopped_by)" owner || { _srun_down; return 1; }
  for x in "" --restart; do
    rc=0; out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5 $x)" || rc=$?
    [ "$rc" != 0 ] || { echo "the line ${x:-again} took up an owner-stopped sandbox: $out"; _srun_down; return 1; }
    assert_contains "$out" "stopped by the owner" || { _srun_down; return 1; }
  done
  ! grep -q '^resume ' "$RT/fake/calls.log" || { echo "it was resumed"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_restart_starts_the_runtime_in_its_sandbox_again() {
  _srun_setup pi || return 1
  local out id root rec first
  local -a line
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  rec="$CEL_REX_STATE/widget-orch.json"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  first="$(tail -1 "$TMUX_FAKE_DIR/runtime.pids")"
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  # Its tmux session survived: the same line alone keeps the agent as it is...
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUX_FAKE_DIR/tmux.log")" 1 || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  # ...and the steward's fix for a deaf wake (cel-steward `sandbox_fix`):
  # its Rex window closed (above: that only ends `cel sandbox attach`), the
  # Rex relaunch line with --restart. The runtime there starts again, from
  # the launch this cel writes; the fake tmux's kill-session is the runtime's
  # end. The sandbox is the same one, running, with its files: nothing more
  # is made, and nothing is stopped or destroyed.
  mkdir -p "$root/keep" && printf 'keep me\n' > "$root/keep/marker"
  printf 'half done\n' > "$root/work/unsaved"
  mapfile -t line < <(jq -r '.relaunch[]' "$rec")
  assert_eq "${line[*]:0:2}" "agent start" || { _srun_down; return 1; }
  rm -f "$TMUX_FAKE_DIR/env"
  # The line names its workspace, as registered.
  printf 'workspaces:\n  alpha: { path: %s }\n' "$RT/ws" > "$RT/registry.yaml"
  out="$(cd "$RT/ws" && CEL_REGISTRY="$RT/registry.yaml" cmd_run "${line[@]:2}" --restart 2>&1)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "stopped the runtime in sandbox $id, to start it again" || { _srun_down; return 1; }
  grep -q '^kill-session -t agent' "$TMUX_FAKE_DIR/tmux.log" || { cat "$TMUX_FAKE_DIR/tmux.log"; _srun_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUX_FAKE_DIR/tmux.log")" 2 || { _srun_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  [ "$(tail -1 "$TMUX_FAKE_DIR/runtime.pids")" != "$first" ] || { echo "the same runtime"; _srun_down; return 1; }
  # --restart starts it fresh.
  ! grep -qx -- --continue "$TMUX_FAKE_DIR/args" || { echo "--restart continued the conversation"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  assert_eq "$(jq -r .sandbox "$rec")" "$id" || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" running || { _srun_down; return 1; }
  assert_eq "$(cat "$root/keep/marker")" "keep me" || { _srun_down; return 1; }
  assert_eq "$(cat "$root/work/unsaved")" "half done" || { _srun_down; return 1; }
  assert_eq "$(grep -c '^create ' "$RT/fake/calls.log")" 1 || { _srun_down; return 1; }
  ! grep -Eq '^(stop|destroy) ' "$RT/fake/calls.log" \
    || { echo "the sandbox itself was touched:"; grep -E '^(stop|destroy) ' "$RT/fake/calls.log"; _srun_down; return 1; }
  _srun_down
}
