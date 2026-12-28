# shellcheck shell=bash
# b302: a launch never goes on with a setting it could not read.
#
# Each reader a launch takes is made to fail ONCE: a stand-in jq or yq, first on PATH, exits 2 on the first
# call whose arguments carry the reader's marker, and passes every other call to the real tool. Each row below
# is one reader and one file; each is run in every mode a launch has (a dry run, a launch, a restart of a live
# agent, a resume of a recorded session). A refused launch exits non-zero, says the file on standard error,
# and makes no session, pane or window; a restart ends nothing. The control test runs the same modes with
# nothing failing, so a refusal is the read's own.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/tests/lib/orch-stub.sh"
source "$CEL_ROOT/tests/lib/read-order.sh"

# THE STAND-IN. It fails once, on a call whose arguments hold <marker>, and then is the real tool.
_b302_once() { # <tool> <marker>
  local tool="$1" marker="$2" real
  real="$(command -v "$tool")" || return 1
  mkdir -p "$T/once"
  cat > "$T/once/$tool" <<SH
#!/bin/bash
case " \$* " in *"$marker"*)
  if [ -e "$T/once/armed" ]; then rm -f -- "$T/once/armed"; echo "$tool: injected read failure" >&2; exit 2; fi ;;
esac
exec "$real" "\$@"
SH
  chmod +x "$T/once/$tool"
  : > "$T/once/armed"
  export PATH="$T/once:$PATH"
}

# The launch's own fixture for a mode: a live agent for a restart, a recorded session for a resume.
_b302_fixture() { # <reader file> <mode>
  local f="$1" mode="$2"
  export CEL_MANIFEST_CACHE="$T/manifest-cache" CEL_YAML_CACHE="$T/yaml-cache" CEL_CONFIG_FILE="$T/config.yaml"
  case "$f" in
    workspace.local.yaml) printf 'env:\n  CEL_TEST_LOCAL_OVERLAY: "1"\n' > "$T/ws/workspace.local.yaml" ;;
    config.yaml) printf 'subagents:\n  alpha.routine: claude-sonnet-5-5\n' > "$CEL_CONFIG_FILE" ;;
  esac
  printf '{"result":{"agents":[]}}\n' > "$T/roster.json"
  case "$mode" in
    restart)
      orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$T/s.jsonl"
      orch_stub_proc 100 widget-orch "$T/ws" omp ;;
    resume) _run_sessions_record "$T/ws/repos/widget" "$T/old.jsonl" ;;
  esac
}

# One launch in a mode, its status in $?, its standard error in $T/err.
_b302_launch() { # <dry|launch|restart|resume>
  local dir="$T/ws"
  case "$1" in
    dry)     (cd "$dir" && cmd_run orchestrator --repo widget --fresh --force --dry-run) ;;
    launch)  (cd "$dir" && cmd_run orchestrator --repo widget --fresh --force) ;;
    restart) (cd "$dir" && cmd_run orchestrator --repo widget --restart) ;;
    resume)  (cd "$dir" && cmd_run orchestrator --repo widget) ;;
  esac >"$T/out" 2>"$T/err" </dev/null
}

# A launch that acts on herdr at all (a start, a keystroke, a close) is a launch that went on.
_b302_acted() {
  [ -s "$HLOG" ] || return 1
  grep -qE '^(agent start|agent stop|pane send-|pane close|tab close|workspace close)' "$HLOG"
}

_b302_case() { # <reader file> <tool> <marker> <mode>
  local file="$1" tool="$2" marker="$3" mode="$4" rc
  orch_stub_setup omp
  _b302_fixture "$file" "$mode"
  _b302_once "$tool" "$marker"
  _b302_launch "$mode"; rc=$?
  if [ -e "$T/once/armed" ]; then
    echo "$file / $mode: the read was never made, so nothing was tested"; orch_stub_teardown; return 1
  fi
  if [ "$rc" -eq 0 ]; then
    echo "$file / $mode: went on with a read that failed"; cat "$T/err"; orch_stub_teardown; return 1
  fi
  case "$(cat "$T/err")" in *"$file"*) : ;; *) echo "$file / $mode: standard error does not name the file:"; cat "$T/err"; orch_stub_teardown; return 1 ;; esac
  if _b302_acted; then echo "$file / $mode: refused, but herdr was told to act:"; cat "$HLOG"; orch_stub_teardown; return 1; fi
  if [ "$mode" = restart ] && [ ! -d "$PROC/100" ]; then echo "$file / restart: the running agent was ended"; orch_stub_teardown; return 1; fi
  orch_stub_teardown
}

_b302_each_mode() { # <reader file> <tool> <marker>
  local mode
  for mode in dry launch restart resume; do
    _b302_case "$1" "$2" "$3" "$mode" || return 1
  done
}

test_b302_a_failed_read_of_agents_yaml_stops_every_launch_mode() {
  _b302_each_mode agents.yaml jq launch_args
}

test_b302_a_failed_read_of_workspace_yaml_stops_every_launch_mode() {
  _b302_each_mode workspace.yaml jq .runtime[
}

test_b302_a_failed_read_of_the_profiles_stops_every_launch_mode() {
  _b302_each_mode workspace.yaml jq role_profiles
}

test_b302_a_failed_read_of_workspace_local_yaml_stops_every_launch_mode() {
  _b302_each_mode workspace.local.yaml jq deflt
}

test_b302_a_failed_conversion_of_workspace_local_yaml_stops_every_launch_mode() {
  _b302_each_mode workspace.local.yaml yq workspace.local.yaml
}

# A sound file whose merge could not be made (no room for it, say) is not a file with a mistake in it.
test_b302_a_merge_that_could_not_be_made_stops_every_launch_mode() {
  _b302_each_mode workspace.local.yaml mktemp merged-
}

# A profile of the overlay that is no map gets through the merge. It is not dropped for the shared file's profile of that
# name, which may bill another account: the launch that needs it stops, and both files are named.
test_b302_a_broken_profile_in_the_overlay_stops_the_launch_that_needs_it() {
  local rc=0
  orch_stub_setup omp
  _b302_fixture workspace.local.yaml dry
  printf 'profiles:\n  mine: oops\nrole_profiles:\n  orchestrator: mine\n' > "$T/ws/workspace.local.yaml"
  _b302_launch dry || rc=$?
  if [ "$rc" -eq 0 ] || ! grep -q '^cel: .*could not read .*workspace.yaml with workspace.local.yaml: a key in it has the wrong type$' "$T/err"; then
    echo "a profile that is a text gave rc=$rc:"; cat "$T/err"; orch_stub_teardown; return 1
  fi
  orch_stub_teardown
}

# The other side of these: a file that is read and is wrong. It is one login's own file, so a mistake in it that keeps it
# from being merged costs its overrides, with a warning, and never the launch.
test_b302_a_mistake_in_workspace_local_yaml_costs_its_overrides_not_the_launch() {
  local mode text rc
  for mode in dry launch restart resume; do
    for text in 'role_profiles: [\n  orchestrator: x\n' 'role_profiles: []\nproducts: 3\n'; do
      [ "$mode" = dry ] || [[ "$text" == *'[\n'* ]] || continue
      orch_stub_setup omp
      _b302_fixture workspace.local.yaml "$mode"
      # shellcheck disable=SC2059
      printf "$text" > "$T/ws/workspace.local.yaml"
      rc=0; _b302_launch "$mode" || rc=$?
      if [ "$rc" -ne 0 ]; then echo "$mode refused over a mistake in the overlay ($text):"; cat "$T/err"; orch_stub_teardown; return 1; fi
      grep -q 'workspace.local.yaml .*ignoring it' "$T/err" || { echo "$mode: no word that the overlay is ignored ($text):"; cat "$T/err"; orch_stub_teardown; return 1; }
      orch_stub_teardown
    done
  done
}

# In a file everybody shares a key of the wrong type is a setting that cannot be read: it stops the launch, in words.
test_b302_a_key_of_the_wrong_type_in_a_shared_file_stops_the_launch_and_says_so() {
  local rc=0
  orch_stub_setup omp
  _b302_fixture workspace.yaml dry
  sed -i '/^role_profiles:/,/^[^ ]/{/^role_profiles:/d;/^ /d}' "$T/ws/workspace.yaml"
  printf 'role_profiles: 3\n' >> "$T/ws/workspace.yaml"
  _b302_launch dry || rc=$?
  if [ "$rc" -eq 0 ] || ! grep -q 'workspace.yaml: a key in it has the wrong type' "$T/err"; then
    echo "role_profiles: 3 gave rc=$rc:"; cat "$T/err"; orch_stub_teardown; return 1
  fi
  orch_stub_teardown
}

# Read after the resume decision has begun: how this runtime resumes. An empty answer said "cannot resume a session",
# and a restart stopped the running agent and started it without its conversation.
test_b302_a_failed_read_of_how_a_runtime_resumes_ends_nothing() {
  _b302_case agents.yaml jq '.resume[' restart || return 1
  _b302_case agents.yaml jq '.resume[' resume || return 1
}

# What a Rex launch reads itself - the runtime's program, the workspace's env as the script is written, and the box's
# memory limits - comes before anything is stopped or opened: the old receipt is in its place, the slice all running
# agents share keeps its limits, and a restart does not say that the agent was stopped. The last row is a launch that
# replaces no live agent: the receipt a dead one left (where it stood, how it was launched) is in its place too.
test_b302_a_rex_restart_that_cannot_read_leaves_the_agent_as_it_was() {
  local D out rc which CEL_READ_NOTE
  local key
  for which in program env slice_max_mb slice_high_mb max_mb swap_max_mb oom_policy dead; do
    key="$which"; [ "$which" != dead ] || key=max_mb
    D="$(mktemp -d)"; CEL_READ_NOTE="$D/note"; : > "$CEL_READ_NOTE"; rc=0
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> %q\n' "$D/systemctl.calls" > "$D/systemctl"; chmod +x "$D/systemctl"
    printf 'agent_memory: {}\n' > "$D/config.yaml"
    out="$(
      _rex_state() { printf '%s' "$D"; }
      _rex_launch_native() { :; }; _rex_preflight() { :; }; _rex_follow_runtime() { :; }; rex_launch_check() { :; }
      _run_restart_back() { :; }; rex_launch_settle() { echo SETTLED; }
      _rex_prev_session() { return 1; }; _rex_launch_line() { printf 'exec true'; }
      _rex_cli() { echo "WENT ON"; exit 9; }
      agent_get() { printf 'true'; }; _rex_launch_env() { :; }
      case "$which" in
        program) agent_get() { cel_read_failed agents.yaml "gone wrong"; return 1; } ;;
        env) _rex_launch_env() { cel_read_failed agents.yaml "gone wrong"; } ;;
        *) CEL_CONFIG_FILE="$D/config.yaml" CEL_AGENT_SYSTEMD_RUN=/bin/true CEL_AGENT_SYSTEMCTL="$D/systemctl"
           cel_config_yq() { case "$2" in *".agent_memory.$key "*) cel_read_failed agents.yaml "gone wrong"; return 2 ;; esac; } ;;
      esac
      session_backend=rex AGENT_ARGS=()
      printf '{"name":"the old one"}\n' > "$(_rex_file widget-orch)"
      if [ "$which" = dead ]; then _rex_launch widget-orch omp "$D" label "" 2>&1
      else _run_restart_in_place orchestrator rex/s/b label "" "" 0 0 widget-orch omp "$D" 2>&1; fi
    )" || rc=$?
    assert_eq "$rc" 75 || { printf '%s: %s\n' "$which" "$out"; return 1; }
    assert_eq "$out" "cel: nothing was started or ended - could not read agents.yaml: gone wrong" || return 1
    grep -q 'the old one' "$D"/widget-orch*.json 2>/dev/null \
      && [ -z "$(find "$D" -name '*.replacing' -o -name '.launch.*' -o -name '*.pending')" ] \
      || { echo "$which: the receipt was moved, or a launch left something:"; ls -A "$D"; return 1; }
    ! grep -q set-property "$D/systemctl.calls" 2>/dev/null \
      || { echo "$which: the shared slice was given other limits:"; cat "$D/systemctl.calls"; return 1; }
    case "$which" in program|env) ;; *) [ -s "$D/systemctl.calls" ] || { echo "$which: the limits were never asked for"; return 1; } ;; esac
  done
}

test_b302_the_refusal_names_a_file_and_its_reason_once() {
  local out rc=0 CEL_READ_NOTE; CEL_READ_NOTE="$(mktemp)"
  cel_read_failed a.yaml "gone wrong"; cel_read_failed a.yaml "gone wrong"; cel_read_failed b.yaml "gone wrong"
  out="$(cel_read_gate 2>&1)" || rc=$?
  assert_eq "$rc" 75 || return 1
  assert_eq "$out" "cel: nothing was started or ended - could not read a.yaml: gone wrong; b.yaml: gone wrong"
}

test_b302_a_failed_read_of_config_yaml_stops_every_launch_mode() {
  _b302_each_mode config.yaml yq subagents
}

# Control: with nothing failing, every mode goes on. The refusals above are the read's own.
test_b302_control_every_launch_mode_goes_on_when_nothing_failed() {
  local mode
  for mode in dry launch restart resume; do
    orch_stub_setup omp
    _b302_fixture config.yaml "$mode"
    _b302_launch "$mode"; local rc=$?
    if [ "$rc" -ne 0 ]; then echo "$mode refused with nothing failed:"; cat "$T/err"; orch_stub_teardown; return 1; fi
    orch_stub_teardown
  done
}

# Nothing is read after the last check: such a read could fail with nobody asking (tests/lib/read-order.sh).
test_b302_a_launch_reads_nothing_after_its_last_check() {
  local mode late
  for mode in dry launch restart resume; do
    orch_stub_setup omp
    _b302_fixture config.yaml "$mode"
    late="$(read_order_watch "$T/order" && _b302_launch "$mode" && read_order_late "$T/order")" \
      || { echo "$mode: $late"; cat "$T/err"; orch_stub_teardown; return 1; }
    [ -z "$late" ] || { echo "$mode: read after the last check:"; printf '%s\n' "$late"; orch_stub_teardown; return 1; }
    orch_stub_teardown
  done
}

# The watch, shown to work: a read after the last gate is named, one before it is not, and no gate at all fails.
test_b302_the_read_order_watch_names_a_late_read() {
  local D late; D="$(mktemp -d)"
  export CEL_CONFIG_FILE="$D/config.yaml"; printf 'a: {early: 1, late: 2}\n' > "$CEL_CONFIG_FILE"
  late="$(read_order_watch "$D/order"; cel_config_get a early >/dev/null; cel_read_gate; cel_config_get a late >/dev/null; read_order_late "$D/order")" || return 1
  case "$late" in *a.early*) echo "an early read was named: $late"; return 1 ;; *a.late*) ;; *) echo "the late read was not named: $late"; return 1 ;; esac
  ! (read_order_watch "$D/order"; cel_config_get a early >/dev/null; read_order_late "$D/order") >/dev/null \
    || { echo "a launch with no gate passed"; return 1; }
}

# A setting that is really empty is none, and is not a failure: an agent with no launch_args launches with
# no extra flags, and the launch does not refuse.
test_b302_a_really_empty_setting_still_means_none() {
  orch_stub_setup omp
  export CEL_MANIFEST_CACHE="$T/manifest-cache" CEL_YAML_CACHE="$T/yaml-cache"
  local out; out="$(agent_launch_args pi)"
  [ -z "$out" ] || { echo "pi has launch args: $out"; orch_stub_teardown; return 1; }
  _b302_fixture agents.yaml dry
  _b302_launch dry; local rc=$?
  [ "$rc" -eq 0 ] || { echo "dry run refused an empty setting:"; cat "$T/err"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

# a5: a reader is handed a manifest cache path and opens it a moment later (lib/manifest.sh _mq). Another process
# that converts a changed manifest removes every superseded pair at once, the one just handed out included, so the
# open fails and the read answers nothing. Reproduced by racing readers against a writer that flips the text: jq
# "No such file or directory", exit 2, an empty launch line. A pair must outlive the conversion that replaces it,
# however old it is; one that was replaced long ago is still removed.
test_b302_a_superseded_manifest_entry_a_reader_holds_survives_the_next_conversion() {
  local M C PA
  M="$(mktemp -d)/agents.yaml"; C="$(mktemp -d)"
  cp "$CEL_ROOT/agents.yaml" "$M"
  export CEL_MANIFEST="$M" CEL_MANIFEST_CACHE="$C"
  PA="$(_manifest_json)" || { echo "the first conversion failed"; return 1; }
  touch -d '3 hours ago' "$PA" "${PA%.json}.yaml" # as on a real box: made long ago, handed out just now
  { cat "$CEL_ROOT/agents.yaml"; printf '# a changed text\n'; } > "$M"
  _manifest_json >/dev/null || { echo "the second conversion failed"; return 1; }
  [ -s "$PA" ] || { echo "the entry a reader was handed was removed by the next conversion: $PA"; return 1; }
  touch -d '2 hours ago' "$PA"
  { cat "$CEL_ROOT/agents.yaml"; printf '# a third text\n'; } > "$M"
  _manifest_json >/dev/null || { echo "the third conversion failed"; return 1; }
  [ ! -e "$PA" ] || { echo "an old superseded entry was kept: $PA"; return 1; }
}
