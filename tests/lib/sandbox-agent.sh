# shellcheck shell=bash
# AN AGENT IN A `fake` SANDBOX, ITS STAND-INS (tests/sandbox-run.test.sh,
# tests/pipeline-steps.test.sh): Rex opens its window, which runs `cel
# sandbox attach`; tmux plays the sandbox's terminal multiplexer; the
# runtime inside records what it sees. Docker is kept out of reach. Source
# lib/common.sh and tests/lib/rt-fixture.sh first.

[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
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
  # Its origin, as every product repo has one: a sandboxed agent starts from
  # the repo's default branch, origin/main.
  _srun_origin widget || return 1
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
    printf '{"session_id":"session:test","initial_windows":[{"window_id":"window:test","block_ids":["block:test"]}]}' ;;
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

# A PRODUCT REPO OF THE FIXTURE'S WORKSPACE, WITH AN ORIGIN OF ITS OWN HOLDING
# its main: $RT/ws/repos/<name> (already committed) gets a bare origin at
# $RT/origin/<name>.git and origin/main, as a clone of it has.
_srun_origin() { # <repo name>
  git init -q --bare "$RT/origin/$1.git" && git -C "$RT/ws/repos/$1" remote add origin "$RT/origin/$1.git" \
    && git -C "$RT/ws/repos/$1" push -q origin main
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

_sbx_count() { "$CEL_ROOT/bin/cel" sandbox list --all | jq 'length'; }
_until() { local i; for i in $(seq 1 100); do eval "$1" && return 0; sleep 0.1; done; echo "never happened: $1"; return 1; }
