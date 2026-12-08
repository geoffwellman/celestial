# shellcheck shell=bash
# An omp agent's heavy commands run as their own process.
#
# omp's bash tool is a shell built into the omp process, and that shell runs a
# bare `bash` or `sh` itself - first on a line, under `time`, its built-in
# `timeout`, `command` or `env`, in `( )`, `$( )`, a pipe, or with `&`: no
# child starts, and the script's memory is the agent's own, never given back.
# On 2026-12-08 an orchestrator went from 0.6 to 3.3 GiB in two minutes on
# `(time timeout 280 bash check.sh)` and was killed for memory three times.
# Three things keep it out, and each is pinned here: every omp launch switches
# the built-in `timeout` off, the guard refuses the bare words when omp itself
# asks, and every role an omp runtime is handed says so.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"
source "$CEL_ROOT/lib/run.sh"

# --- the guard ------------------------------------------------------------------

_oop_refused() { # <command> <word -> path it must name>...
  local c="$1" v w; shift
  v="$(guard_omp_own_process "$c")"
  case "$v" in deny*) ;; *) echo "not refused: $c"; return 1 ;; esac
  for w in "$@"; do
    assert_contains "$v" "$w" || { echo "refusal of [$c] does not say: $w"; return 1; }
  done
}

test_omp_guard_refuses_a_bare_timer_or_shell_and_names_the_path() {
  # the line that killed an orchestrator, and the forms measured to stay inside omp
  _oop_refused '(time timeout 280 bash check.sh solo) > out 2>&1' \
    '`timeout` -> /usr/bin/timeout' '`bash` -> /bin/bash' '`time` -> ' || return 1
  _oop_refused 'timeout 30 bash -c "echo hi"' '`timeout` -> /usr/bin/timeout' '`bash` -> /bin/bash' || return 1
  _oop_refused 'sh x.sh' '`sh` -> /bin/sh' || return 1
  local c
  for c in '( timeout 30 bash -c "echo hi" ) & wait' \
           'time bash -c "echo hi"' \
           '{ time -p bash x.sh; } 2>&1 | /usr/bin/tail -1' \
           'bash tests/run.sh guard-roles.test.sh' \
           'cd /tmp && bash x.sh & wait' \
           'bash -c "cd repo && make"' \
           'x=$(bash file); echo "$x"' \
           'echo "$(bash file)"' \
           'cat script | bash' \
           'bash < script' \
           '2>/dev/null bash x.sh' \
           '"bash" x.sh' \
           'X=1 Y="a b" bash x.sh' \
           'command bash x.sh' \
           'env -u A B=1 bash x.sh' \
           'if ! timeout 5 true; then echo no; fi' \
           'while sh poll.sh; do :; done' \
           'for f in a b; do timeout 5 bash "$f"; done' \
           'case "$k" in a) bash a.sh;; esac' \
           'timeout -k 5 -s KILL 10s cel fleet' \
           'FOO=1 timeout 5 ls' \
           'time cel fleet --json'; do
    _oop_refused "$c" || return 1
  done
  # a heredoc written to a file is data; running the file with a bare bash is not
  _oop_refused $'cat > /tmp/x.sh <<EOF\ntimeout 5 sh z\nEOF\nbash /tmp/x.sh' '`bash` -> /bin/bash' || return 1
  # no one-off is offered: the adapters add theirs unless the reason names it
  assert_contains "$(guard_omp_own_process 'bash x.sh')" 'no CEL_GUARD_ALLOW_ONCE override covers this'
}

# What starts a real process, and what is not a command at all, passes: a
# path, whatever a real process runs, quoted text, data.
test_omp_guard_leaves_paths_quoted_text_and_data_alone() {
  local c v
  for c in '/usr/bin/timeout 280 /bin/bash check.sh solo > out 2>&1' \
           '( /usr/bin/time /usr/bin/timeout 60 bash file ) & wait' \
           '/bin/bash -c "echo a; timeout 5 bash y; time z"' \
           "/bin/bash -c 'cd x && timeout 5 bash y'" \
           '/usr/bin/env bash x.sh; nice bash x.sh; setsid -w bash x.sh; nohup bash x.sh; exec bash x.sh' \
           'cel box offload -- bash tests/run.sh x; cel box build-slot -- cargo test' \
           'cel inbox send widget-orch "run it as: timeout 60 bash check.sh; then time it"' \
           'cel inbox send widget-orch "head $(git rev-parse HEAD): use timeout 60 bash y" --workspace plane' \
           "cel pr review widget#3 changes --head abc --by r --note 'time bash x; timeout 5 sh y'" \
           'echo "timeout 5 bash x" && X="run bash now" /bin/true' \
           'git commit -m "time to bash the timeout" && grep -rn timeout lib/ | head' \
           'command -v bash timeout; type time; which sh; hash bash' \
           'time=5; timeout=30 cel fleet; local sh=1; export bash=2' \
           'cmd=(timeout 60 bash x.sh); a+=(sh time); "${cmd[@]}"' \
           $'args=(\n  timeout 5\n  bash x.sh\n)\necho ok' \
           'case "$rt" in bash|sh) echo shell;; time) echo t;; timeout) echo to;; esac' \
           'timeout() { /usr/bin/timeout "$@"; }; echo time' \
           $'python3 - <<EOF\ntimeout = 30\ntime = 5\nsh = 1\nEOF' \
           $'/usr/bin/python3 - <<\'EOF\'\nimport time\ntime.sleep(1)\nbash = 2\nEOF' \
           $'/bin/bash <<\'EOF\'\ntimeout 5 bash x\nEOF' \
           'for sh in a b; do echo "$sh"; done; [ "$x" = bash ] && [[ $y == time ]]' \
           '# timeout 5 bash x' \
           'echo time; echo timeout; printf "%s\n" sh bash' \
           'sleep 5; env | grep X; time; timeout'; do
    v="$(guard_omp_own_process "$c")"
    assert_eq "$v" "" || { echo "refused: $c"; return 1; }
  done
}

# The rule is omp's alone: the classifier applies it when the process that
# asked is omp itself, whatever the role, and ahead of a one-off. pi loads the
# same adapter, and its bash tool starts a real shell.
_oop_asker() { # <program name> -> $T/<name>: asks the classifier, as an adapter does, from a process of that name
  T="${T:-$(mktemp -d)}"
  printf '#!/bin/bash\nout="$(bash "$CEL_ROOT/tools/hooks/guard-classify.sh" command "$1" "$2")"\nprintf "%%s" "$out"\n' > "$T/$1"
  chmod +x "$T/$1"
}
test_omp_guard_is_applied_when_omp_itself_asks_and_only_then() {
  local T; T="$(mktemp -d)"
  _oop_asker omp; _oop_asker pi
  local v
  v="$(cd "$T" && ./omp "$T" 'timeout 60 bash check.sh')"
  assert_contains "$v" 'deny on omp' || { rm -rf "$T"; return 1; }
  assert_contains "$v" '/usr/bin/timeout' || { rm -rf "$T"; return 1; }
  # a one-off does not buy it back
  v="$(cd "$T" && ./omp "$T" 'CEL_GUARD_ALLOW_ONCE=1 bash check.sh')"
  assert_contains "$v" 'deny on omp' || { rm -rf "$T"; return 1; }
  # the path, and a message that only mentions the words, pass
  assert_eq "$(cd "$T" && ./omp "$T" '/usr/bin/timeout 60 /bin/bash check.sh')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(cd "$T" && ./omp "$T" 'cel inbox send widget-orch "wrap it in timeout 60 bash x; time it"')" allow || { rm -rf "$T"; return 1; }
  # another runtime's shell is a real one
  assert_eq "$(cd "$T" && ./pi "$T" 'timeout 60 bash check.sh')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- the launch -----------------------------------------------------------------
# omp reads PI_DISABLE_TIMEOUT_BUILTIN once, from the environment it starts
# with. Each launch kind's line is built as its launcher builds it and run:
# what the runtime finds in its environment is what counts.

_oop_home() {
  T="$(mktemp -d)"; export HOME="$T/home"; mkdir -p "$HOME"
  unset PI_CODING_AGENT_DIR CEL_PI_AGENT_DIR CEL_OMP_AGENT_DIR CEL_SESSION_ID OMP_GATEWAY_TOKEN PI_DISABLE_TIMEOUT_BUILTIN
}
_oop_gate() { # <launch role> <runtime> [K=V the launcher adds...] -> PI_DISABLE_TIMEOUT_BUILTIN as the runtime finds it
  local role="$1" rt="$2"; shift 2
  local -a GATEWAY_ENV=() LAUNCH_ENV_EXTRA=("$@") LAUNCH_ENV_KEEP=()
  bash -c "$(_run_launch_env "$role" "$T" "$T/role.md" "" "$rt") sh -c 'printf %s \"\${PI_DISABLE_TIMEOUT_BUILTIN-unset}\"'"
}
test_omp_launch_core_switches_the_builtin_timeout_off() {
  _oop_home; assert_eq "$(_oop_gate core omp)" 1 || { rm -rf "$T"; return 1; }; rm -rf "$T"
}
test_omp_launch_orchestrator_switches_the_builtin_timeout_off() {
  _oop_home; assert_eq "$(_oop_gate orchestrator omp CEL_PRODUCT=widget)" 1 || { rm -rf "$T"; return 1; }; rm -rf "$T"
}
test_omp_launch_solo_switches_the_builtin_timeout_off() {
  _oop_home; assert_eq "$(_oop_gate solo omp CEL_PRODUCT=widget)" 1 || { rm -rf "$T"; return 1; }; rm -rf "$T"
}
test_omp_launch_lane_switches_the_builtin_timeout_off() {
  _oop_home; assert_eq "$(_oop_gate solo omp CEL_PRODUCT=widget CEL_LANE=ui)" 1 || { rm -rf "$T"; return 1; }; rm -rf "$T"
}
test_omp_launch_lead_switches_the_builtin_timeout_off() {
  _oop_home; assert_eq "$(_oop_gate lead omp CEL_PRODUCT=widget)" 1 || { rm -rf "$T"; return 1; }; rm -rf "$T"
}
# A reviewer's and a team member's lines end in the scrub: it leaves this alone.
test_omp_launch_reviewer_switches_the_builtin_timeout_off() {
  _oop_home; assert_eq "$(_oop_gate reviewer omp "CEL_REVIEW_CHECKOUT=$T")" 1 || { rm -rf "$T"; return 1; }; rm -rf "$T"
}
test_omp_launch_team_member_switches_the_builtin_timeout_off() {
  _oop_home
  assert_eq "$(_oop_gate member omp CEL_PRODUCT=widget CEL_TEAM=login CEL_TEAM_ROLE=builder CEL_TEAM_MEMBER=widget-login-builder)" 1 \
    || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Only omp has the built-in: no other runtime's launch carries the switch.
test_omp_launch_switch_is_omps_alone() {
  _oop_home
  assert_eq "$(_oop_gate solo claude)" unset || { rm -rf "$T"; return 1; }
  assert_eq "$(_oop_gate solo pi)" unset || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The whole launch, as `cel agent start` prints it: a product's agent and core.
test_omp_launch_lines_of_a_product_agent_and_core_carry_the_switch() {
  local T; T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/bin"
  printf '#!/usr/bin/env bash\n[ "$*" = "agent list" ] || exit 1\nprintf '"'"'{"result":{"agents":[]}}\\n'"'"'\n' > "$T/bin/herdr"
  chmod +x "$T/bin/herdr"; export PATH="$T/bin:$PATH"
  printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
  local out
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--kind omp" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "PI_DISABLE_TIMEOUT_BUILTIN=1" || { rm -rf "$T"; return 1; }
  _run_core_default() { case "$1" in runtime) echo omp ;; model) echo m/x ;; thinking) echo low ;; esac; }
  out="$(cd /tmp && CEL_CORE_DIR="$T/core" cmd_run core --dry-run 2>/dev/null)"
  assert_contains "$out" "agent start core --kind omp" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "PI_DISABLE_TIMEOUT_BUILTIN=1" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- the role -------------------------------------------------------------------
# Every role file an omp runtime is handed - core's, a product agent's, a
# lead's, a reviewer's, a team member's scope packet - is written by one
# function, and ends with the rule. Another runtime's is the role as given.
test_omp_role_text_states_the_rule_for_every_role_and_no_other_runtime() {
  local T; T="$(mktemp -d)"
  local tag body AGENT_ARGS=() AGENT_ROLE_FILE=""
  for tag in core orchestrator solo lead reviewer member; do
    _run_agent_args omp "$tag" "the $tag role" 0 "$T" "$T/omp-$tag.md" || { rm -rf "$T"; return 1; }
    body="$(cat "$T/omp-$tag.md")"
    assert_contains "$body" "the $tag role" || { rm -rf "$T"; return 1; }
    assert_contains "$body" 'a heavy command runs as its own process' || { echo "no rule in an omp $tag role"; rm -rf "$T"; return 1; }
    assert_contains "$body" '/bin/bash script.sh' || { rm -rf "$T"; return 1; }
    assert_contains "$body" '/usr/bin/timeout N <command>' || { rm -rf "$T"; return 1; }
    assert_contains "$body" '/usr/bin/time <command>' || { rm -rf "$T"; return 1; }
    _run_agent_args claude "$tag" "the $tag role" 0 "$T" "$T/claude-$tag.md" || { rm -rf "$T"; return 1; }
    assert_eq "$(cat "$T/claude-$tag.md")" "the $tag role" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
