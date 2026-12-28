# shellcheck shell=bash
# b302: a launch line that could not be read is not a stale launch line. When the expected line cannot be
# built because a read failed, the steward names nothing to anybody, restarts nothing, keeps its record of
# what it already said, says that it could not judge, and looks again on its next pass; `cel update` and
# `cel doctor` say "could not be judged", not "older launch line".
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/update.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/tests/lib/orch-stub.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# THE STAND-IN, as in read-or-stop.test.sh: a jq that fails once on a call whose arguments hold <marker>.
_jb_once() { # <marker>
  local real; real="$(command -v jq)" || return 1
  mkdir -p "$T/once"
  cat > "$T/once/jq" <<SH
#!/bin/bash
case " \$* " in *"$1"*)
  if [ -e "$T/once/armed" ]; then rm -f -- "$T/once/armed"; echo "jq: injected read failure" >&2; exit 2; fi ;;
esac
exec "$real" "\$@"
SH
  chmod +x "$T/once/jq"
  : > "$T/once/armed"
  export PATH="$T/once:$PATH"
}

# The steward's stale step against this fake box, its stderr in $T/steward.err.
_jb_step() {
  rt_fixture_install || return 1
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
  printf '_CEL_VERSION=1\ncel_build_sha() { cat "%s/build" 2>/dev/null || printf abc1234; }\n' "$T" > "$T/stubs.sh"
  CEL_STEWARD_STATE="$T/steward-state" CEL_BRIDGE_TEST_STUBS="$T/stubs.sh" \
    "$CEL_ROOT/bin/cel" steward --step stale_orchestrators >"$T/steward.out" 2>"$T/steward.err"
}
_jb_raised() {
  jq -r 'select(.from == "steward" and .to == "root" and (.message | startswith("steward: after the update"))) | .message' \
    "$T/inbox/alpha.jsonl" 2>/dev/null
}
_jb_argv() {
  local line
  line="$( (cmd_run orchestrator --workspace alpha --fresh --force --dry-run) 2>/dev/null \
    | sed -n 's/^herdr agent start [^ ]* --kind [^ ]* --pane <pane> -- //p')"
  # shellcheck disable=SC2086
  printf '%s\n' omp $line
}

# A running orchestrator whose argv has one flag its launch line does not (--other-flag), so the steward has a
# real difference to report once it can read the launch line.
_jb_setup() {
  orch_stub_setup omp
  export CEL_UPDATE_DIR="$T/upd" CEL_INBOX_DIR="$T/inbox" CEL_MANIFEST_CACHE="$T/manifest-cache" CEL_YAML_CACHE="$T/yaml-cache"
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$T/s.jsonl"
  local -a argv; mapfile -t argv < <(_jb_argv)
  orch_stub_proc 100 widget-orch "$T/ws" "${argv[@]}" --other-flag
  printf 'aaaaaaa' > "$T/build"
}

test_b302_steward_does_not_call_an_agent_stale_on_a_read_that_failed() {
  _jb_setup
  _jb_once launch_args
  _jb_step
  [ -e "$T/once/armed" ] && { echo "the launch line was never read, so nothing was tested"; orch_stub_teardown; return 1; }
  [ "$(_jb_raised | wc -l | tr -d ' ')" = 0 ] || { echo "the steward named a stale agent:"; _jb_raised; orch_stub_teardown; return 1; }
  [ ! -e "$CEL_UPDATE_DIR/orch-stale-reported" ] || { echo "the steward recorded a report it did not make"; orch_stub_teardown; return 1; }
  grep -q "could not be judged" "$T/steward.out" || { echo "the steward did not say it could not judge:"; cat "$T/steward.out" "$T/steward.err"; orch_stub_teardown; return 1; }
  # the next pass reads the launch line, and the same difference is said, once
  printf 'bbbbbbb' > "$T/build"; _jb_step
  [ "$(_jb_raised | wc -l | tr -d ' ')" = 1 ] || { echo "the next pass did not say the difference:"; cat "$T/steward.err"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

# A model the agent's session keeps is told from a difference by the runtime's model flag, read after the launch line.
test_b302_a_failed_read_of_the_model_flag_while_comparing_is_no_verdict() {
  _jb_setup
  local out
  eval "$(declare -f _run_kept_model | sed '1s/_run_kept_model/_jb_kept_model/')"
  out="$(
    _run_kept_model() {
      agent_model_flag() { echo read >> "$T/flag-read"; cel_read_failed agents.yaml "gone wrong"; return 1; }
      _jb_kept_model "$@"
    }
    _update_stale_orchestrators 0
  )"
  [ -s "$T/flag-read" ] || { echo "the flag was never read, so nothing was tested: $out"; orch_stub_teardown; return 1; }
  printf '%s' "$out" | grep -q "could not be judged" || { echo "update did not say it could not be judged:"; printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  ! printf '%s' "$out" | grep -q "older launch line" || { echo "update called it an older launch line:"; printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  # nothing was kept of it: the next look reads again, and says the difference there is
  out="$(_update_stale_orchestrators 0)"
  printf '%s' "$out" | grep -q "older launch line" || { echo "the next look did not judge again:"; printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

test_b302_update_says_could_not_be_judged_not_older_launch_line() {
  _jb_setup
  _jb_once launch_args
  local out; out="$(_update_stale_orchestrators 0)"
  [ -e "$T/once/armed" ] && { echo "the launch line was never read, so nothing was tested"; orch_stub_teardown; return 1; }
  printf '%s' "$out" | grep -q "could not be judged" || { echo "update did not say it could not be judged:"; printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  ! printf '%s' "$out" | grep -q "older launch line" || { echo "update called it an older launch line:"; printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}
