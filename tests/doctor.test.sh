# shellcheck shell=bash
# `cel doctor` - the box services line.
#
# Nothing here touches the live box: CEL_SERVICES_D is a fixture directory and
# the gateway config is a fixture file.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/doctor.sh"
source "$CEL_ROOT/tests/lib/serve-fixture.sh"

_doctor_setup() {
  T="$(mktemp -d)"
  export CEL_SERVICES_D="$T/services.d"
  export CEL_CONFIG_FILE="$T/config.yaml"
  mkdir -p "$CEL_SERVICES_D"
}
_doctor_teardown() { rm -rf "$T"; unset CEL_SERVICES_D CEL_CONFIG_FILE; }

test_doctor_compares_runtime_versions_with_the_manifest() {
  _doctor_setup
  local PATH="$T:$PATH" a pin out form fix
  for a in pi omp claude; do
    pin="$(agent_get "$a" version)"
    case "$a" in
      pi) form='%s'; fix="tools/pi/install.sh install $pin" ;;
      omp) form='omp v%s'; fix='install_pinned_binary agents omp' ;;
      claude) form='%s (Claude Code)'; fix="claude install $pin" ;;
    esac
    printf '#!/bin/sh\necho "%s"\n' "$(printf "$form" 0.0.1)" > "$T/$a"
    chmod +x "$T/$a"
    out="$(doctor_agent_bin_line "$a" 2>&1)"
    { assert_contains "$out" "$a (0.0.1)" && assert_contains "$out" "older than agents.yaml's $pin" && assert_contains "$out" "$fix"; } \
      || { _doctor_teardown; return 1; }
    printf '#!/bin/sh\necho "%s"\n' "$(printf "$form" "$pin")" > "$T/$a"
    out="$(doctor_agent_bin_line "$a" 2>&1)"
    [[ "$out" == *"$pin"* && "$out" != *'Fix:'* ]] || { echo "$out"; _doctor_teardown; return 1; }
    # cel update goes past the pin: named, never offered a downgrade
    printf '#!/bin/sh\necho "%s"\n' "$(printf "$form" 999.0.0)" > "$T/$a"
    out="$(doctor_agent_bin_line "$a" 2>&1)"
    [[ "$out" == *"999.0.0"*"newer than agents.yaml's $pin"* && "$out" != *'Fix:'* ]] || { echo "$out"; _doctor_teardown; return 1; }
  done
  _doctor_teardown
}

# One line: how many the box declares and how many are actually answering.
test_doctor_counts_box_services() {
  _doctor_setup
  printf '{"name":"cel-auth-broker","port":47311,"health":"/"}\n' > "$CEL_SERVICES_D/cel-auth-broker.json"
  local out; out="$(doctor_box_services_line)"
  assert_contains "$out" "box services: 1 declared"
  assert_contains "$out" "healthy"
  _doctor_teardown
}

# A box with a gateway in its config and nothing in services.d is a gateway
# nobody is watching, and doctor is where that gets said out loud.
test_doctor_says_the_gateway_is_not_supervised() {
  _doctor_setup
  cel_config_set gateway gateway_port 47411
  assert_contains "$(doctor_box_services_line)" "cel gateway install"
  printf '{"name":"cel-auth-gateway","port":47411}\n' > "$CEL_SERVICES_D/cel-auth-gateway.json"
  ! printf '%s' "$(doctor_box_services_line)" | grep -q "not supervised" \
    || { echo "doctor calls a supervised gateway unsupervised"; _doctor_teardown; return 1; }
  _doctor_teardown
}

# A BOX UNIT RUNS THE INSTALLED CEL. A cel-* user unit whose ExecStart names a
# worktree's cel is named, with the path and what rewrites it; one naming the
# installed cel, or the runtime under ~/.local/share/cel/bin/current, is not.
test_doctor_flags_a_box_unit_running_a_cel_outside_the_installed_plane() {
  _doctor_setup
  export CEL_SYSTEMD_DIR="$T/units"; mkdir -p "$CEL_SYSTEMD_DIR"
  local wt="$T/solo/celestial/CEL-AH-x" out
  printf '[Service]\nExecStart=/bin/bash -lc '\''exec "%s/bin/cel" steward'\''\n' "$wt" > "$CEL_SYSTEMD_DIR/cel-steward.service"
  printf '[Service]\nExecStart=%s/bin/cel dash --port 7770\n' "$CEL_ROOT" > "$CEL_SYSTEMD_DIR/cel-dash.service"
  printf '[Service]\nExecStart=%%h/.local/share/cel/bin/current/cel sandbox-proxy\n' > "$CEL_SYSTEMD_DIR/cel-sandbox-proxy.service"
  out="$(doctor_unit_roots_lines)"
  unset CEL_SYSTEMD_DIR
  assert_contains "$out" "cel-steward.service runs $wt/bin/cel, outside the installed cel ($CEL_ROOT/bin/cel) - the installed cel rewrites it: cel doctor" \
    || { _doctor_teardown; return 1; }
  assert_eq "$(printf '%s\n' "$out" | grep -c .)" "1" || { _doctor_teardown; return 1; }
  _doctor_teardown
}

# ...and a unit that runs under another checkout: a drop-in's Environment
# CEL_ROOT= or a bin directory of another checkout's on its PATH (what the
# disk timers' drop-ins carry), and a drop-in-only unit. The installed bin on
# a PATH, and the box's ordinary directories, are not named.
test_doctor_flags_a_unit_running_under_another_checkouts_root_or_bin() {
  _doctor_setup
  export CEL_SYSTEMD_DIR="$T/units"
  local wt="$T/solo/celestial/CEL-AH-x" u="$T/units" out
  mkdir -p "$wt/bin" "$u/cel-disk-monitor.service.d" "$u/cel-extra.service.d"
  printf '#!/bin/sh\n' > "$wt/bin/cel"; chmod +x "$wt/bin/cel"
  printf '[Service]\nExecStart=/bin/true\n' > "$u/cel-disk-monitor.service"
  printf '[Service]\nExecStart=\nExecStart=%%h/.local/share/cel/bin/current/cel disk monitor\nEnvironment="CEL_ROOT=%s"\nEnvironment="PATH=%s/.local/bin:%s/bin:%s/bin:/usr/bin:/bin"\n' \
    "$wt" "$T/home" "$wt" "$CEL_ROOT" > "$u/cel-disk-monitor.service.d/50-headroom.conf"
  printf '[Service]\nExecStart=\nExecStart="%s/bin/cel" decide bridge tick\n' "$wt" > "$u/cel-extra.service.d/override.conf"
  out="$(doctor_unit_roots_lines)"
  unset CEL_SYSTEMD_DIR
  assert_contains "$out" "cel-disk-monitor.service sets CEL_ROOT=$wt, outside the installed cel ($CEL_ROOT/bin/cel) - the installed cel rewrites it: cel update" \
    || { _doctor_teardown; return 1; }
  assert_contains "$out" "cel-disk-monitor.service puts $wt/bin on its PATH, outside the installed cel" || { _doctor_teardown; return 1; }
  assert_contains "$out" "cel-extra.service runs $wt/bin/cel, outside the installed cel ($CEL_ROOT/bin/cel) - point it at $CEL_ROOT/bin/cel" \
    || { _doctor_teardown; return 1; }
  assert_eq "$(printf '%s\n' "$out" | grep -c .)" "3" || { printf '%s\n' "$out"; _doctor_teardown; return 1; }
  _doctor_teardown
}

test_doctor_reports_ledgered_and_unledgered_servers() {
  local t
  t="$(mktemp -d)"
  export CEL_SERVE_STATE="$t/state" CEL_SERVE_SYSTEMCTL="$t/systemctl" CEL_SERVE_PROC_DATA='' CEL_SERVE_PROC_ROOT="$t/proc"
  mkdir -p "$CEL_SERVE_STATE"
  serve_fixture_alive 1234
  printf '%s\n' '{"name":"demo","unit":"cel-serve-demo","owner":"worker","workspace":"alpha","started_at":100,"ttl_seconds":3600,"port":5173}' > "$CEL_SERVE_STATE/demo.json"
  printf '%s\n' '[{"pid":1234,"memory_mb":70,"age_seconds":500,"managed":false}]' > "$t/adopt.json"
  export CEL_SERVE_ADOPT_DATA="$(cat "$t/adopt.json")"
  cat > "$CEL_SERVE_SYSTEMCTL" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *ControlGroup*) printf '/user.slice/cel-serve-demo.service\n';;
esac
EOF
  chmod +x "$CEL_SERVE_SYSTEMCTL"
  local out; out="$(doctor_serve_line)"
  assert_contains "$out" "preview servers: 1 ledgered, 1 unledgered" || { rm -rf "$t"; return 1; }
  assert_contains "$out" "cel serve list" || { rm -rf "$t"; return 1; }
  # a count and a pointer, never the inventory itself
  assert_eq "$(printf '%s\n' "$out" | grep -c .)" 1 || { rm -rf "$t"; return 1; }
  case "$out" in *pid:1234*) echo "doctor listed an unledgered server: $out"; rm -rf "$t"; return 1 ;; esac
  unset CEL_SERVE_STATE CEL_SERVE_SYSTEMCTL CEL_SERVE_PROC_DATA CEL_SERVE_ADOPT_DATA CEL_SERVE_PROC_ROOT
  rm -rf "$t"
}

# ----------------------------------------------------------------
# DOCTOR JUDGES A WORKSPACE WITH ITS OWN ENV LOADED. A `setup:` check such as
# `test -n "$WIDGET_KEY"` reads a value from that workspace's gitignored
# env.local; in a bare login shell it would fail on a correctly configured box.
_setup_ws() { # <dir> <yaml-setup-block>
  mkdir -p "$1"
  cat > "$1/workspace.yaml" <<'YAML'
name: fixture
kind: personal
setup:
  - name: widget key
    check: 'test -n "$WIDGET_KEY"'
    hint: put WIDGET_KEY in env.local
YAML
}

test_doctor_setup_check_reads_the_workspace_env_local() {
  _doctor_setup
  _setup_ws "$T/alpha"
  printf 'export WIDGET_KEY=abc123\n' > "$T/alpha/env.local"
  local out; out="$(doctor_setup_lines "$T/alpha" alpha)" || { echo "doctor_setup_lines failed"; _doctor_teardown; return 1; }
  assert_eq "$out" ""
  _doctor_teardown
}

test_doctor_setup_check_with_the_value_absent_still_fails() {
  _doctor_setup
  _setup_ws "$T/alpha"
  local out; out="$(doctor_setup_lines "$T/alpha" alpha)"
  assert_contains "$out" "widget key"
  assert_contains "$out" "unmet"
  assert_contains "$out" "env.local"
  _doctor_teardown
}

# A value that is MISSING and an env that could not be READ are different
# findings. Reporting the second as the first sends someone to add a key they
# already added.
test_doctor_says_when_the_env_could_not_be_read_at_all() {
  _doctor_setup
  _setup_ws "$T/alpha"
  printf 'export WIDGET_KEY=(\n' > "$T/alpha/env.local"   # unparseable
  local out; out="$(doctor_setup_lines "$T/alpha" alpha)"
  assert_contains "$out" "could not be read"
  case "$out" in *unmet*) echo "an unreadable env is reported as a missing value"; _doctor_teardown; return 1;; esac
  _doctor_teardown
}

# Two workspaces, one variable, two values: doctor runs each check in a
# subshell, so neither the first workspace's env nor doctor's own leaks.
test_doctor_workspace_envs_do_not_leak_into_each_other() {
  _doctor_setup
  _setup_ws "$T/alpha"; printf 'export WIDGET_KEY=alpha\n' > "$T/alpha/env.local"
  _setup_ws "$T/beta";  printf 'export WIDGET_KEY=beta\n'  > "$T/beta/env.local"
  local tmp
  for w in alpha beta; do
    tmp="$(mktemp)"
    yq -y --arg v "$w" '.setup[0].check = ("test \"$WIDGET_KEY\" = " + $v)' \
      "$T/$w/workspace.yaml" > "$tmp" && mv "$tmp" "$T/$w/workspace.yaml"
  done
  local a b
  a="$(doctor_setup_lines "$T/alpha" alpha)" || { echo "doctor_setup_lines failed"; _doctor_teardown; return 1; }
  b="$(doctor_setup_lines "$T/beta" beta)" || { echo "doctor_setup_lines failed"; _doctor_teardown; return 1; }
  assert_eq "$a" ""
  assert_eq "$b" ""
  assert_eq "${WIDGET_KEY:-}" ""
  _doctor_teardown
}

# A CHECKOUT NOBODY TOLD YOU WAS STALE. Every conclusion drawn from a stale
# `$ws/repos/<repo>` is about the wrong tree: one line, the count, the cure.
_doctor_repo_fixture() { # -> $T/clone, behind origin/main by $1 commits
  T="$(mktemp -d)"
  local g=(git -c user.email=t@t -c user.name=t) i
  git -C "$T" init -q -b main "$T/origin" >/dev/null 2>&1 || { mkdir -p "$T/origin"; git -C "$T/origin" init -q -b main; }
  "${g[@]}" -C "$T/origin" commit -q --allow-empty -m base
  git clone -q "$T/origin" "$T/clone"
  for i in $(seq 1 "${1:-0}"); do
    "${g[@]}" -C "$T/origin" commit -q --allow-empty -m "ahead $i"
  done
}

test_doctor_says_how_far_behind_a_checkout_is() {
  _doctor_repo_fixture 3
  local out; out="$(doctor_checkout_behind_line "$T/clone" alpha/widget)"
  assert_contains "$out" "3 commits behind"
  assert_contains "$out" "alpha/widget"
  # the remedy names the remote and branch it counted against
  assert_contains "$out" "git -C $T/clone pull --ff-only origin main"
  rm -rf "$T"
}

# The remedy it gives actually brings the checkout level with the default
# branch, even when the branch tracks some other upstream.
test_doctor_remedy_for_a_stale_default_branch_clears_the_finding() {
  _doctor_repo_fixture 2
  git -C "$T/clone" config branch.main.merge refs/heads/elsewhere
  local out cmd; out="$(doctor_checkout_behind_line "$T/clone" alpha/widget)"
  cmd="${out#* - }"
  eval "$cmd" >/dev/null 2>&1 || { echo "remedy failed: $cmd"; rm -rf "$T"; return 1; }
  assert_eq "$(doctor_checkout_behind_line "$T/clone" alpha/widget)" ""
  rm -rf "$T"
}

# A feature branch is behind the default branch by design, and pulling it
# would not change that: no finding - and no network, so an unreachable
# origin changes nothing (any fetch or remote query would print UNKNOWN).
test_doctor_says_nothing_about_a_checkout_on_a_feature_branch() {
  _doctor_repo_fixture 3
  git -C "$T/clone" checkout -q -b feature
  git -C "$T/clone" remote set-url origin "$T/unreachable"
  local out
  out="$(doctor_checkout_behind_line "$T/clone" alpha/widget)" \
    || { echo "the check itself failed on a feature branch"; rm -rf "$T"; return 1; }
  assert_eq "$out" "" || { rm -rf "$T"; return 1; }
  git -C "$T/clone" checkout -q --detach
  assert_eq "$(doctor_checkout_behind_line "$T/clone" alpha/widget)" ""
  rm -rf "$T"
}

# The default branch is read from the local origin/HEAD, never asked of the
# network; without it the check says it cannot tell, and how to fix that.
test_doctor_without_a_local_origin_head_says_so_without_asking_the_network() {
  _doctor_repo_fixture 3
  git -C "$T/clone" remote set-head origin -d
  git -C "$T/clone" remote set-url origin "$T/unreachable"
  local out; out="$(doctor_checkout_behind_line "$T/clone" alpha/widget)"
  assert_contains "$out" "UNKNOWN" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "git -C $T/clone remote set-head origin --auto"
  rm -rf "$T"
}

test_doctor_says_nothing_about_a_current_checkout() {
  _doctor_repo_fixture 0
  local out
  out="$(doctor_checkout_behind_line "$T/clone" alpha/widget)" \
    || { echo "the check itself failed on a healthy checkout"; return 1; }
  assert_eq "$out" ""
  rm -rf "$T"
}

# A checkout that cannot be asked is UNKNOWN and says so. Silence here would
# read as "up to date", which is the failure this whole check exists for.
test_doctor_calls_an_unaskable_checkout_unknown() {
  _doctor_repo_fixture 0
  git -C "$T/clone" remote remove origin
  assert_contains "$(doctor_checkout_behind_line "$T/clone" alpha/widget)" "UNKNOWN"
  rm -rf "$T"
}

# ----------------------------------------------------------------
# AN AFK MODE THAT STAYS ON BECAUSE NOBODY TURNED IT OFF is how a fortnight of
# unattended merges happens. `--until` expires on its own, and doctor is where
# an AFK left on past that hour is said out loud - the operator who thinks
# they are driving must not be surprised by an agent acting.
_doctor_afk_fixture() { T="$(mktemp -d)"; export CEL_AFK_STATE="$T/afk"; }
_doctor_afk_teardown() { rm -rf "$T"; unset CEL_AFK_STATE; }

test_doctor_says_nothing_about_a_live_afk() {
  _doctor_afk_fixture
  source "$CEL_ROOT/lib/afk.sh"
  cmd_afk on --until '+8h' --reason 'asleep' >/dev/null
  assert_contains "$(doctor_afk_line)" "AFK on until"
  case "$(doctor_afk_line)" in *expired*) echo "doctor calls a live AFK expired"; _doctor_afk_teardown; return 1;; esac
  _doctor_afk_teardown
}

test_doctor_reports_an_afk_left_on_past_its_until() {
  _doctor_afk_fixture
  source "$CEL_ROOT/lib/afk.sh"
  cmd_afk on --until '2020-01-01T00:00:00Z' >/dev/null
  local out; out="$(doctor_afk_line)"
  assert_contains "$out" "expired"
  assert_contains "$out" "cel afk off"
  _doctor_afk_teardown
}

test_doctor_is_silent_when_afk_was_never_armed() {
  _doctor_afk_fixture
  source "$CEL_ROOT/lib/afk.sh"
  assert_eq "$(doctor_afk_line)" ""
  _doctor_afk_teardown
}

# GC'S LINES, OR WHY THERE ARE NONE. Doctor says what the last gc sweep left
# (`cel gc doctor-lines`: here, worktrees it could not identify). With no
# runtime built for the checkout it cannot ask, and says so once - never
# nothing, which would read as a gc with nothing to report.
test_doctor_says_gc_lines_or_why_it_has_none() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  local T out; T="$(mktemp -d)"
  printf '{"unidentified":3}\n' > "$T/kept.json"
  out="$(CEL_GC_KEPT_STATE="$T/kept.json" XDG_DATA_HOME="$T/no-runtime" doctor_gc_lines 2>&1)"
  assert_eq "$out" "$(c_warn 'gc: no gc lines - cel: runtime not built: run cel update')" || { rm -rf "$T"; return 1; }
  rt_fixture_install || { rm -rf "$T"; return 1; }
  out="$(CEL_GC_KEPT_STATE="$T/kept.json" doctor_gc_lines 2>&1)"
  assert_eq "$out" "$(c_warn 'gc: 3 worktrees unidentified - cel gc --dry-run to see them')" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The ssh alias check matches the declared alias as a literal, standalone
# Host token, never a regex: a dot is not any character, and a wildcard Host
# pattern is not the entry.
_doctor_ssh_fixture() { # <ssh-config-body>
  T="$(mktemp -d)"
  mkdir -p "$T/home/.ssh" "$T/bin"
  printf '%s\n' "$1" > "$T/home/.ssh/config"
  printf 'name: alpha\ngithub:\n  user: acct-b\n  ssh_host: gh.acct-b\n' > "$T/workspace.yaml"
  printf '#!/usr/bin/env bash\necho "Logged in to github.com account acct-b (keyring)"\n' > "$T/bin/gh"
  chmod +x "$T/bin/gh"
}
_doctor_ssh_run() { HOME="$T/home" PATH="$T/bin:$PATH" doctor_github_account alpha "$T" 2>&1; }

test_doctor_ssh_alias_accepts_the_literal_host_token() {
  _doctor_ssh_fixture $'Host other gh.acct-b\n  HostName github.com'
  local out rc=0; out="$(_doctor_ssh_run)" || rc=$?
  assert_eq "$rc" 0
  assert_contains "$out" "ssh alias gh.acct-b"
  rm -rf "$T"
}
test_doctor_ssh_alias_is_not_a_regex() {
  _doctor_ssh_fixture $'Host ghXacct-b\n  HostName github.com'
  assert_fails _doctor_ssh_run
  rm -rf "$T"
}
test_doctor_ssh_alias_is_not_satisfied_by_a_wildcard_pattern() {
  _doctor_ssh_fixture $'Host gh.*\n  HostName github.com'
  assert_fails _doctor_ssh_run
  rm -rf "$T"
}
# ssh matches Host patterns case-insensitively, and so does this check.
test_doctor_ssh_alias_matches_regardless_of_case() {
  _doctor_ssh_fixture $'host GH.Acct-B\n  HostName github.com'
  local rc=0; _doctor_ssh_run >/dev/null || rc=$?
  assert_eq "$rc" 0
  rm -rf "$T"
}

# Leaked inbox watchers are invisible until something counts them. Doctor
# counts watchers, and says so in red over a bound.
test_doctor_exec_load_is_quiet_green_under_the_bound() {
  _doctor_watch_counts() { printf '4 1'; }
  local out; out="$(doctor_exec_load_line)"; local rc=$?
  assert_eq "$rc" "0"
  assert_contains "$out" "inbox watchers: 4"
  assert_contains "$out" "bash watchers still running: 1"
}
test_doctor_exec_load_is_red_over_the_bound() {
  _doctor_watch_counts() { printf '182 0'; }
  assert_fails doctor_exec_load_line
}

# THE PROCESS RATE (b262, b268): the kernel's count now against the steward's
# samples. <minutes ago>:<count> is a sample; <minutes ago>:<count>:<secs>:<name=count,...>
# is a sample whose look kept those services' starts; a fifth field is the
# sample's boot (1796000000 when absent). A minus in front of the minutes dates
# the sample in the future. The clock is frozen, so a sample's age is exact and
# so is every rate that comes of it.
_doctor_started_box() { # <count now> <sample>...
  T="$(mktemp -d)"; export CEL_PROC_DIR="$T/proc" CEL_SAMPLES_FILE="$T/samples.jsonl"
  mkdir -p "$T/proc"; printf 'cpu 1\nbtime 1796000000\nprocesses %s\n' "$1" > "$T/proc/stat"; shift
  NOW_FIXED=1800000000
  date() { if [ "${1:-}" = +%s ]; then printf '%s\n' "$NOW_FIXED"; else command date "$@"; fi; }
  local s ago count secs svc boot watch
  for s in "$@"; do
    IFS=: read -r ago count secs svc boot <<<"$s"
    watch=""
    [ -z "${secs:-}" ] || watch=",\"watch\":{\"secs\":$secs,\"services\":$(jq -cn --arg s "${svc:-}" 'if $s == "" then {} else $s | split(",") | map(split("=") | {(.[0]): (.[1] | tonumber)}) | add end')}"
    printf '{"ts":"%s","load":1,"panes":[],"started":%s,"boot":%s%s}\n' \
      "$(date -u -d "@$(( NOW_FIXED - ago * 60 ))" +%Y-%m-%dT%H:%M:%SZ)" "$count" "${boot:-1796000000}" "$watch"
  done > "$T/samples.jsonl"
  _doctor_started_by() { printf 'most now from cel-steward 520'; }
}
# One steward pass is 317 a second for a minute and a half, going on right now:
# over the half hour the box is at 100, and the line is green. The sample of two
# minutes ago alone would say 300.
test_doctor_one_burst_does_not_turn_the_process_rate_red() {
  # a little over the round number, here and below, so a few seconds passing before the line is read change nothing
  _doctor_started_box 1180840 28:1012000 13:1060000 2:1144000
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$out" "processes started: 100/sec over the last 28 min (usual here 68 over only 13 min of samples; highest in them 84; red over 1000)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_doctor_a_lasting_process_rate_is_red_and_names_who_starts_the_most() {
  _doctor_started_box 2681680 28:1000000 13:1270000 2:1468000
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$out" "processes started: 1001/sec over the last 28 min (usual here 300 over only 13 min of samples; highest in them 300; red over 1000) - most now from cel-steward 520" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# No verdict where there is nothing to judge by: samples only of the last ten
# minutes, or older than half an hour, or from before the box booted, or a
# steward from before the samples kept the count.
test_doctor_process_rate_is_not_judged_without_a_sample_to_judge_by() {
  local out
  _doctor_started_box 9000000 9:1000 45:1000
  out="$(doctor_started_line)" || { echo "red with no sample: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "not judged yet" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  _doctor_started_box 9000000 20:1000
  sed -i 's/"boot":1796000000/"boot":1700000000/' "$T/samples.jsonl"
  assert_contains "$(doctor_started_line)" "not judged yet" || { rm -rf "$T"; return 1; }
  printf '{"ts":"2026-01-01T00:00:00Z","load":1,"panes":[]}\nnot json\n' > "$T/samples.jsonl"
  assert_contains "$(doctor_started_line)" "not judged yet" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The runtime's watch as a line: the three that start the most, and how many
# were seen; nothing from a runtime that does not know the word.
test_doctor_says_who_starts_the_most_processes() {
  T="$(mktemp -d)"; rt_bin_dir() { printf '%s' "$T"; }
  printf '#!/bin/sh\n[ "$1 $2" = "processes-started 10" ] || exit 9\nprintf "2310 10\\n520 cel-steward\\n120 widget-orch\\n61 cel-dash\\n9 other\\n"\n' > "$T/cel"; chmod +x "$T/cel"
  assert_eq "$(_doctor_started_by)" "most now from cel-steward 520, widget-orch 120, cel-dash 61 (of 710 whose starter was seen, 2310 started in 10 s)" || { rm -rf "$T"; return 1; }
  printf '#!/bin/sh\necho "cel 0.5.0 (abc)"\n' > "$T/cel"
  assert_eq "$(_doctor_started_by)" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE JUDGEMENT (b268): red over 1,000 a second in total; a service over 60 a
# second in three of the steward's samples of the last twenty minutes; and the
# usual and the highest of the day, which the line states beside the rate.
test_doctor_an_ordinary_days_rate_is_green() {
  _doctor_started_box 2283520 28:1000000 13:1900000 2:2200000
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "processes started: 764/sec over the last 28 min" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_doctor_over_1000_a_second_is_red_and_names_who_starts_the_most() {
  _doctor_started_box 2681680 28:1000000 13:1900000 2:2200000
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "processes started: 1001/sec over the last 28 min" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" " - most now from cel-steward 520" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_doctor_a_service_over_60_a_second_in_three_samples_is_red_and_named() {
  _doctor_started_box 1000000 15:1000000:10:cel-dash=610 10:1000000:10:cel-dash=610 5:1000000:10:cel-dash=610
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" " - cel-dash has started over 60 a second for 15 min (now 61), a service that should start few" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_doctor_a_service_over_60_in_two_of_three_samples_is_green() {
  _doctor_started_box 1000000 15:1000000:10:cel-dash=610 10:1000000:10:cel-dash=610 5:1000000:10:cel-dash=50
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  case "$out" in *"has started over"*) echo "named a service: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
# The steward's look leaves agents out of its services: an agent at 330 a second
# is in the total, which is green, and no service is named for it.
test_doctor_an_agents_330_a_second_is_green_and_named_nowhere() {
  _doctor_started_box 1297000 15:1000000:10: 10:1099000:10: 5:1198000:10:
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "processes started: 330/sec over the last 15 min" || { echo "$out"; rm -rf "$T"; return 1; }
  case "$out" in *"has started over"*) echo "named: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
# Samples from before the watch carry no services: no evidence either way, never an error.
test_doctor_samples_without_a_watch_are_green_and_still_say_the_rate() {
  _doctor_started_box 1168000 28:1000000 13:1000000 2:1000000
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "processes started: 100/sec over the last 28 min" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Only the samples of the last twenty minutes count: the one of twenty-five
# minutes is out, which leaves two of the three, and two are no judgement.
test_doctor_a_sample_older_than_20_minutes_does_not_count() {
  _doctor_started_box 1000000 25:1000000:10:cel-dash=610 10:1000000:10:cel-dash=610 5:1000000:10:cel-dash=610
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Ten-minute samples for five hours, the rate at each (the 30 minutes before it)
# 340 a second, and three of them 764: the usual is the median (340), not the mean.
test_doctor_usual_and_highest_are_the_median_and_the_max_of_the_day() {
  local specs=() a
  for a in $(seq 0 10 300); do specs+=("$a:$(( 20400 * (300 - a) + (a <= 100 ? 763200 : 0) ))"); done
  _doctor_started_box 6883200 "${specs[@]}"
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$out" "processes started: 340/sec over the last 30 min (usual here 340, highest in a day 764; red over 1000)" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The same samples for two hours only: the usual says how little it is built on.
# A point ten minutes old pairs with the sample twenty minutes older, so the
# spike step gives 976 there (not 764): 1171200 over 1200 seconds.
test_doctor_says_so_when_the_usual_is_from_under_3_hours() {
  local specs=() a
  for a in $(seq 0 10 120); do specs+=("$a:$(( 20400 * (300 - a) + (a <= 100 ? 763200 : 0) ))"); done
  _doctor_started_box 6883200 "${specs[@]}"
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$out" "processes started: 340/sec over the last 30 min (usual here 340 over only 110 min of samples; highest in them 976; red over 1000)" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE WATCH'S JUDGEMENT IS OF THIS BOOT, OF REAL TIME, AND OF SPANNING TIME (b268,
# review). A look from before a boot is no evidence; a sample dated in the future
# (after a clock step) is not in it; three samples must span at least eight minutes,
# so three runs one after another are not three pieces of evidence.
test_doctor_three_red_samples_from_before_a_boot_are_no_evidence() {
  _doctor_started_box 1000000 15:1000000:10:cel-dash=610:1700000000 10:1000000:10:cel-dash=610:1700000000 5:1000000:10:cel-dash=610:1700000000
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  case "$out" in *"has started over"*) echo "named: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
# The file's order: three samples dated in the future, then the quiet ones written since.
test_doctor_three_red_samples_dated_in_the_future_are_no_evidence() {
  _doctor_started_box 1000000 -30:1000000:10:cel-dash=610 -25:1000000:10:cel-dash=610 -20:1000000:10:cel-dash=610 5:1000000:10: 3:1000000:10: 1:1000000:10:
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  case "$out" in *"has started over"*) echo "named: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
# Three red samples within two minutes are one burst, not three steward passes.
test_doctor_three_red_samples_within_two_minutes_are_no_judgement() {
  _doctor_started_box 1000000 4:1000000:10:cel-dash=610 3:1000000:10:cel-dash=610 2:1000000:10:cel-dash=610
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  case "$out" in *"has started over"*) echo "named: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
# A sample dated in the future is not a point of the day's usual: its rate would
# run from a partner over a span that has not happened.
test_doctor_a_sample_dated_in_the_future_is_no_point_of_the_usual() {
  _doctor_started_box 1180000 30:1000000 20:1000000 10:1000000 -5:1180000
  local out rc=0; out="$(doctor_started_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$out" "processes started: 100/sec over the last 30 min (usual here 0 over only 20 min of samples; highest in them 0; red over 1000)" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ONE WATCHER PER PARENT, IN BOTH SHAPES. A fixture /proc (CEL_PROC_DIR, read
# only under the suite): a bash watcher with its line-loop subshell, tail and
# jq; a Rust watcher (one process) for another agent and, in the mixed
# window, one for the bash watcher's agent too; a bash all-workspaces watcher with
# no --parent and its subshell; a Rust one with no --parent; a bash watcher
# started through env; and processes that only mention the words.
_doctor_watch_proc() { # <pid> <ppid> <comm> argv...
  local d="$CEL_PROC_DIR/$1"
  mkdir -p "$d"
  printf '%s (%s) S %s %s 0 0\n' "$1" "$3" "$2" "$1" >"$d/stat"
  printf '%s\0' "${@:4}" >"$d/cmdline"
}
_doctor_watch_fixture() {
  T="$(mktemp -d)"
  export CEL_PROC_DIR="$T/proc"
  local root="$T/plane" rust="$T/data/cel/bin/current/cel"
  _doctor_watch_proc 100 1 pi pi
  _doctor_watch_proc 501 100 bash bash "$root/bin/cel" inbox watch --for a --parent 100
  _doctor_watch_proc 502 501 bash bash "$root/bin/cel" inbox watch --for a --parent 100
  _doctor_watch_proc 503 501 tail tail -n 0 -F -s 5 --pid=100 "$T/inbox/a.jsonl"
  _doctor_watch_proc 504 501 jq jq -nRr --unbuffered --arg who a --arg dir "$T/inbox/" .
  _doctor_watch_proc 200 1 omp omp
  _doctor_watch_proc 601 200 cel "$rust" inbox watch --for b --workspace w --parent 200
  _doctor_watch_proc 602 100 cel "$rust" inbox watch --for a --parent 100
  _doctor_watch_proc 300 1 node node agent.mjs
  _doctor_watch_proc 701 300 bash bash "$root/bin/cel" inbox watch --for root --all-workspaces
  _doctor_watch_proc 702 701 bash bash "$root/bin/cel" inbox watch --for root --all-workspaces
  _doctor_watch_proc 801 400 cel "$rust" inbox watch --for root
  _doctor_watch_proc 901 900 cel /usr/bin/env bash "$root/bin/cel" inbox watch --parent 900
  _doctor_watch_proc 950 1 grep grep -c 'inbox watch' notes.txt
  _doctor_watch_proc 951 1 vim vim inbox notes watch
}
test_doctor_counts_inbox_watchers_once_per_parent_in_both_shapes() {
  _doctor_watch_fixture
  # parents 100 (bash + Rust), 200 (Rust), 300 (bash, no --parent), 400 (Rust,
  # no --parent), 900 (bash through env); bash at 100, 300 and 900
  assert_eq "$(_doctor_watch_counts)" "5 3"
  local out; out="$(doctor_exec_load_line)"
  assert_contains "$out" "inbox watchers: 5 (bound 60)"
  assert_contains "$out" $'\nbash watchers still running: 3'
  rm -rf "$T"
}
test_doctor_counts_no_bash_watchers_once_only_rust_ones_remain() {
  _doctor_watch_fixture
  rm -rf "$CEL_PROC_DIR"/{501,502,503,504,701,702,901}
  assert_eq "$(_doctor_watch_counts)" "3 0"
  rm -rf "$T"
}
# --- b306: a watch of every workspace says in its lock what it follows; doctor names one that follows fewer than
# are registered, and judges no watch it cannot read: a lock with no record (a watch from before it), or a watch with
# no --parent, which keeps no lock.
_doctor_follow_fixture() { # two registered workspaces, one running watch of every workspace for root, parent 100
  T="$(mktemp -d)"
  export CEL_PROC_DIR="$T/proc" XDG_RUNTIME_DIR="$T/run"
  export CEL_REGISTRY="$T/registry.yaml"
  mkdir -p "$T/alpha" "$T/beta" "$T/run/cel-inbox-watch"
  printf 'workspaces:\n  alpha:\n    path: %s\n  beta:\n    path: %s\n' "$T/alpha" "$T/beta" > "$CEL_REGISTRY"
  _doctor_watch_proc 100 1 pi pi
  _doctor_watch_proc 700 100 cel "$T/bin/cel" inbox watch --all-workspaces --for root --parent 100
}
_doctor_follow_down() { unset CEL_PROC_DIR XDG_RUNTIME_DIR CEL_REGISTRY; rm -rf "$T"; }
test_doctor_names_a_watch_of_every_workspace_that_follows_fewer_than_are_registered() {
  _doctor_follow_fixture
  printf 'follows\nalpha\n' > "$XDG_RUNTIME_DIR/cel-inbox-watch/root.100.lock"
  local out rc=0 bad=""
  out="$(doctor_watch_follow_lines)" || rc=$?
  _doctor_follow_down
  [ "$rc" = 1 ] || bad="a watch that follows fewer than are registered is a failure: rc $rc"
  case "$out" in *"for root (pid 700) follows 1 of 2 registered workspaces; not following beta"*) ;; *) bad="${bad:-it names the watch and what it does not follow: $out}" ;; esac
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}
test_doctor_says_nothing_of_a_watch_that_follows_every_registered_workspace() {
  _doctor_follow_fixture
  printf 'follows\nbeta\nalpha\n' > "$XDG_RUNTIME_DIR/cel-inbox-watch/root.100.lock"
  local out rc=0
  out="$(doctor_watch_follow_lines)" || rc=$?
  _doctor_follow_down
  assert_eq "$rc" 0 || return 1
  assert_eq "$out" "" || return 1
}
test_doctor_does_not_judge_a_watch_from_before_the_record() {
  _doctor_follow_fixture
  : > "$XDG_RUNTIME_DIR/cel-inbox-watch/root.100.lock"
  local out rc=0
  out="$(doctor_watch_follow_lines)" || rc=$?
  _doctor_follow_down
  assert_eq "$rc" 0 || return 1
  assert_eq "$out" "" || return 1
}
# A registry changed after the watch's lock, and within the look interval, is not judged yet; the same
# change older than the interval is named. The mtimes are set, not waited for.
test_doctor_does_not_judge_a_registry_change_the_watch_has_not_had_to_look_at_yet() {
  _doctor_follow_fixture
  printf 'follows\nalpha\n' > "$XDG_RUNTIME_DIR/cel-inbox-watch/root.100.lock"
  touch -d '3 hours ago' "$XDG_RUNTIME_DIR/cel-inbox-watch/root.100.lock"
  touch -d '1 minute ago' "$CEL_REGISTRY"
  local rc1=0 rc2=0 out1 out2 bad=""
  out1="$(doctor_watch_follow_lines)" || rc1=$?
  touch -d '2 hours ago' "$CEL_REGISTRY"
  out2="$(doctor_watch_follow_lines)" || rc2=$?
  _doctor_follow_down
  [ "$rc1" = 0 ] && [ -z "$out1" ] || bad="a change a minute old is not judged yet: rc $rc1: $out1"
  [ "$rc2" = 1 ] || bad="${bad:-the same change two hours old is named: rc $rc2}"
  case "$out2" in *"follows 1 of 2 registered workspaces; not following beta"*) ;; *) bad="${bad:-two hours old names the watch: $out2}" ;; esac
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}
_doctor_pi_fixture() {
  _doctor_setup
  export CEL_REGISTRY="$T/registry.yaml"
  export CEL_PI_AGENT_DIR="$T/pi"
  mkdir -p "$T/ws" "$T/pi"
  cat >"$T/registry.yaml" <<EOF
workspaces:
  alpha:
    path: $T/ws
    remote: null
EOF
  cat >"$T/ws/workspace.yaml" <<'EOF'
name: alpha
runtime: { worker: pi }
worker_profiles:
  default: { runtime: pi, model: claude-opus-4 }
EOF
}

test_doctor_reports_expired_pi_anthropic_credential_with_relogin_fix() {
  _doctor_pi_fixture
  printf '{"anthropic":{"access":"fixture-token","expires":1}}\n' >"$T/pi/auth.json"
  local out; out="$(doctor_pi_anthropic_lines "$T/ws" alpha)"
  assert_contains "$out" "expired"
  assert_contains "$out" "pi /login"
  assert_contains "$out" "via: gateway"
  _doctor_teardown
}

test_doctor_reports_valid_pi_anthropic_credential() {
  _doctor_pi_fixture
  printf '{"anthropic":{"access":"fixture-token","expires":4102444800000}}\n' >"$T/pi/auth.json"
  assert_contains "$(doctor_pi_anthropic_lines "$T/ws" alpha)" "valid"
  _doctor_teardown
}

test_doctor_ignores_pi_login_for_reviewer_only_profile_routed_via_gateway() {
  _doctor_pi_fixture
  cat >"$T/ws/workspace.yaml" <<'EOF'
name: alpha
runtime: { worker: pi }
review: { runtime: pi, model: sonnet }
role_profiles: { reviewer: review-pi }
worker_profiles:
  review-pi: { runtime: pi, model: claude-opus-5-5 }
EOF
  printf '{"anthropic":{"access":"fixture-token","expires":1}}\n' >"$T/pi/auth.json"
  local out; out="$(doctor_pi_anthropic_lines "$T/ws" alpha)"
  case "$out" in
    *"pi Anthropic credential"*) echo "doctor incorrectly requires pi login for gateway-routed reviewer"; _doctor_teardown; return 1 ;;
  esac
  _doctor_teardown
}

test_doctor_keeps_pi_login_warning_when_reviewer_profile_is_shared_with_worker() {
  _doctor_pi_fixture
  cat >"$T/ws/workspace.yaml" <<'EOF'
name: alpha
runtime: { worker: pi }
review: { runtime: pi, model: sonnet }
role_profiles: { reviewer: review-pi, worker: review-pi }
worker_profiles:
  review-pi: { runtime: pi, model: claude-opus-5-5 }
EOF
  printf '{"anthropic":{"access":"fixture-token","expires":1}}\n' >"$T/pi/auth.json"
  local out; out="$(doctor_pi_anthropic_lines "$T/ws" alpha)"
  assert_contains "$out" "pi Anthropic credential expired"
  _doctor_teardown
}

test_doctor_check_workspaces_runs_github_account_check() {
  _doctor_setup
  mkdir -p "$T/ws"
  printf 'name: alpha\ngithub: { user: fixture-account }\n' >"$T/ws/workspace.yaml"
  printf 'repos/\nspikes/\n.cel/\n' >"$T/ws/.gitignore"
  local out
  out="$(
    (
      registry_names() { printf 'alpha\n'; }
      registry_path() { printf '%s' "$T/ws"; }
      registry_remote() { printf 'https://example.invalid/alpha'; }
      fleet_mail_doctor_line() { return 0; }
      doctor_pi_anthropic_lines() { return 0; }
      doctor_github_account() { printf 'github-account-check %s\n' "$1"; }
      ws_repo_names() { return 0; }
      doctor_setup_lines() { return 0; }
      doctor_ws_local_summary() { return 0; }
      doctor_ws_local_lines() { return 0; }
      doctor_ws_contract_lines() { return 0; }
      ws_runtime() { printf 'bash'; }
      agent_get() { printf 'bash'; }
      check_workspaces
    ) 2>&1
  )"
  assert_contains "$out" "github-account-check alpha"
  _doctor_teardown
}

# The review policy is read as land reads it, and what would refuse a land is
# a doctor error: a typo'd key, at the workspace or on a repo.
test_doctor_reports_a_review_policy_land_would_refuse() {
  _doctor_setup
  mkdir -p "$T/ws"
  printf 'name: alpha\nreview:\n  extras:\n    - focus: security\n      paths: [a]\nrepos:\n  - name: widget\n    review: oops\n' >"$T/ws/workspace.yaml"
  printf 'repos/\nspikes/\n.cel/\n' >"$T/ws/.gitignore"
  local out
  out="$(
    (
      registry_names() { printf 'alpha\n'; }
      registry_path() { printf '%s' "$T/ws"; }
      registry_remote() { printf 'https://example.invalid/alpha'; }
      fleet_mail_doctor_line() { return 0; }
      doctor_pi_anthropic_lines() { return 0; }
      doctor_github_account() { return 0; }
      ws_repo_names() { return 0; }
      doctor_setup_lines() { return 0; }
      doctor_ws_local_summary() { return 0; }
      doctor_ws_local_lines() { return 0; }
      doctor_ws_contract_lines() { return 0; }
      ws_runtime() { printf 'bash'; }
      agent_get() { printf 'bash'; }
      check_workspaces || true   # it fails, as it should; the lines are what is asserted
    ) 2>&1
  )"
  assert_contains "$out" "alpha: workspace.yaml review: unknown key(s) extras" || { _doctor_teardown; return 1; }
  assert_contains "$out" "cel pr land refuses its PRs until it is fixed" || { _doctor_teardown; return 1; }
  _doctor_teardown
}

# The copy of a workspace's mail store: a good one is a green line, a late or bad one fails the pass.
test_doctor_fails_on_a_store_copy_that_is_late() {
  _doctor_setup
  mkdir -p "$T/ws"
  printf 'name: alpha\n' >"$T/ws/workspace.yaml"
  printf 'repos/\nspikes/\n.cel/\n' >"$T/ws/.gitignore"
  local bad out
  for bad in 0 1; do
    out="$(
      (
        registry_names() { printf 'alpha\n'; }
        registry_path() { printf '%s' "$T/ws"; }
        registry_remote() { printf 'https://example.invalid/alpha'; }
        fleet_mail_doctor_line() { return 0; }
        doctor_store_copy_line() { printf '%s: its copy, %s\n' "$1" "$bad"; return "$bad"; }
        doctor_pi_anthropic_lines() { return 0; }
        doctor_github_account() { return 0; }
        ws_repo_names() { return 0; }
        doctor_setup_lines() { return 0; }
        doctor_ws_local_summary() { return 0; }
        doctor_ws_local_lines() { return 0; }
        doctor_ws_contract_lines() { return 0; }
        ws_runtime() { printf 'bash'; }
        agent_get() { printf 'bash'; }
        check_workspaces && echo "pass ok" || echo "pass failed"
      ) 2>&1
    )"
    assert_contains "$out" "alpha: its copy, $bad" || { _doctor_teardown; return 1; }
    case "$bad" in 0) assert_contains "$out" "pass ok" ;; 1) assert_contains "$out" "pass failed" ;; esac || { _doctor_teardown; return 1; }
  done
  _doctor_teardown
}

# A workspace still setting the retired review.post is told it posts nothing.
test_doctor_says_review_post_no_longer_posts_verdicts() {
  local w; w="$(mktemp -d)"
  printf 'name: alpha\nreview:\n  model: m\n' > "$w/workspace.yaml"
  assert_eq "$(doctor_review_post_line "$w" alpha)" "" || { rm -rf "$w"; return 1; }
  printf '  post: github\n' >> "$w/workspace.yaml"
  local out; out="$(doctor_review_post_line "$w" alpha)"
  assert_contains "$out" "alpha: review.post: github no longer posts verdicts" || { rm -rf "$w"; return 1; }
  assert_contains "$out" "cel pr review" || { rm -rf "$w"; return 1; }
  rm -rf "$w"
}

# The box's settings are config.yaml's `box:`; for one day they were `host:`.
# While a `host:` section is there, doctor says to rename it (it is still read).
test_doctor_warns_while_config_has_host() {
  _doctor_setup
  assert_eq "$(doctor_box_config_lines)" "" || { _doctor_teardown; return 1; }
  printf 'box:\n  min_available_mb: 3072\n' >"$CEL_CONFIG_FILE"
  assert_eq "$(doctor_box_config_lines)" "" || { _doctor_teardown; return 1; }
  printf 'host:\n  min_available_mb: 3072\n' >>"$CEL_CONFIG_FILE"
  local out; out="$(doctor_box_config_lines)"
  assert_contains "$out" "has a host: section - the name is box:" || { _doctor_teardown; return 1; }
  assert_contains "$out" "until v0.7" || { _doctor_teardown; return 1; }
  _doctor_teardown
}

# Every box key nothing reads is named with the line to delete, and every legacy
# name still read is named with the release it stops being read in. The file
# holds one planted provider key in two sections: no output may print it, and
# the live keys beside the dead ones are not named.
test_doctor_names_each_dead_and_legacy_box_key_and_never_prints_a_secret() {
  _doctor_setup
  cat >"$CEL_CONFIG_FILE" <<'YAML'
classifier:
  key: sk-planted-doctor-7f3a # gitleaks:allow (a planted test value)
  provider: openrouter
  model: some/model
  router:
    provider: openrouter
    min_confidence: 0.5
console:
  key: sk-planted-doctor-7f3a # gitleaks:allow (a planted test value)
  router:
    min_confidence: 0.9
gateway:
  broker_port: 9123
  gateway_port: 8317
YAML
  local out k; out="$(doctor_box_config_lines)"
  for k in classifier.provider classifier.model classifier.router.min_confidence console.router.min_confidence gateway.broker_port; do
    assert_contains "$out" "$k" || { printf '%s\n' "$out"; _doctor_teardown; return 1; }
  done
  assert_contains "$out" "gateway.gateway_port" || { _doctor_teardown; return 1; }
  assert_contains "$out" "has a console: section - the name is classifier:" || { _doctor_teardown; return 1; }
  assert_contains "$out" "until v0.7" || { _doctor_teardown; return 1; }
  case "$out" in *'sets classifier.router.provider'*|*'sets gateway.port'*) printf '%s\n' "$out"; _doctor_teardown; return 1;; esac
  case "$out" in *sk-planted-doctor-7f3a*) echo "doctor printed a provider key"; _doctor_teardown; return 1;; esac
  _doctor_teardown
}

# After cel update has moved the provider key (classifier: holds it, console:
# none), console: is no longer a rename to make: doctor says it is kept only
# for a rollback and when it can go.
test_doctor_console_after_the_key_moved_is_named_as_rollback_only() {
  _doctor_setup
  printf 'classifier:\n  key_env: OR_KEY\nconsole:\n  router:\n    provider: openrouter\n' >"$CEL_CONFIG_FILE"
  local out; out="$(doctor_box_config_lines)"
  assert_contains "$out" "keeps a console: section only for a rollback" || { printf '%s\n' "$out"; _doctor_teardown; return 1; }
  case "$out" in *'the name is classifier:'*) printf '%s\n' "$out"; _doctor_teardown; return 1;; esac
  _doctor_teardown
}

# A box config holding only live keys is quiet.
test_doctor_box_config_is_quiet_on_live_keys() {
  _doctor_setup
  printf 'box:\n  min_available_mb: 3072\nclassifier:\n  key_env: OR_KEY\n  router:\n    provider: openrouter\n    model: a/b\nupdate:\n  channel: main\ngateway:\n  port: 8317\n' >"$CEL_CONFIG_FILE"
  assert_eq "$(doctor_box_config_lines)" "" || { _doctor_teardown; return 1; }
  _doctor_teardown
}

# A workspace.yaml holding a review.runtime (ignored: reviewers run on pi) names
# it with the line to delete; a clean one is quiet, and a top-level tools: -
# live, cel ws sync checks each tool is on PATH - is never named.
test_doctor_names_the_dead_workspace_keys_and_is_quiet_on_a_clean_file() {
  local w out; w="$(mktemp -d)"
  printf 'name: alpha\nrepos: []\ntools: [gh]\nreview:\n  model: m\n' >"$w/workspace.yaml"
  assert_eq "$(doctor_dead_workspace_lines "$w" alpha)" "" || { rm -rf "$w"; return 1; }
  printf 'name: alpha\ntools: [gh]\nreview:\n  runtime: claude\n  model: m\n' >"$w/workspace.yaml"
  out="$(doctor_dead_workspace_lines "$w" alpha)"
  assert_contains "$out" "alpha: review.runtime is ignored - reviewers always run on pi" || { rm -rf "$w"; return 1; }
  assert_contains "$out" "Remove the review.runtime line" || { rm -rf "$w"; return 1; }
  case "$out" in *tools*) echo "doctor named the live tools: key: $out"; rm -rf "$w"; return 1;; esac
  rm -rf "$w"
}

# A box with the sandbox units but no sandbox spend yet: no spend.jsonl,
# alerts.jsonl, receipts/ or heartbeats. Under bin/cel's `set -euo pipefail`
# the Sandboxes section must still print its line and let doctor carry on.
test_doctor_sandbox_lines_survive_a_fresh_sandbox_dir() {
  local t out rc=0; t="$(mktemp -d)"
  mkdir -p "$t/data/cel/sandbox" "$t/bin"
  printf '#!/bin/sh\necho inactive\n' >"$t/bin/systemctl"; chmod +x "$t/bin/systemctl"
  out="$(XDG_DATA_HOME="$t/data" PATH="$t/bin:$PATH" bash -c '
    set -euo pipefail
    source "$CEL_ROOT/lib/doctor.sh"
    _doctor_sandbox_lines
    echo "after-sandboxes"' 2>&1)" || rc=$?
  rm -rf "$t"
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "sandboxes: 0 live, USD 0.00" || return 1
  assert_contains "$out" "after-sandboxes"
}

# Doctor says which Daytona API each key reaches and where a new sandbox is
# made: v2 once any key is there (the v0 key reaches v2 too), v0 when the owner
# pins it (CEL_SANDBOX_DAYTONA_API=v0) - and warns of live sandboxes whose API
# has no key. Never a key's value.
test_doctor_says_which_daytona_api_each_key_reaches() {
  local t out; t="$(mktemp -d)"
  mkdir -p "$t/data/cel/sandbox/keys" "$t/data/cel/sandbox/receipts" "$t/bin"
  printf '#!/bin/sh\necho inactive\n' >"$t/bin/systemctl"; chmod +x "$t/bin/systemctl"
  _dk() { env -u DAYTONA_API_URL -u DAYTONA_V2_API_URL XDG_DATA_HOME="$t/data" PATH="$t/bin:$PATH" \
    bash -c 'set -euo pipefail; source "$CEL_ROOT/lib/doctor.sh"; _doctor_sandbox_lines' 2>&1; }
  local kf="$t/data/cel/sandbox/keys/lifecycle.env"
  printf '{"provider":"daytona","state":"running","id":"a"}\n' >"$t/data/cel/sandbox/receipts/a.json"
  printf '{"provider":"daytona","api":"v2","state":"stopped","id":"b"}\n' >"$t/data/cel/sandbox/receipts/b.json"
  printf '{"provider":"daytona","api":"v2","state":"destroyed","id":"c"}\n' >"$t/data/cel/sandbox/receipts/c.json"
  # No key: the provider is off, and the live sandboxes cannot be reached.
  out="$(_dk)"
  assert_contains "$out" "daytona: no key (DAYTONA_V2_API_KEY or DAYTONA_API_KEY in $kf) - the daytona provider is off" || { rm -rf "$t"; return 1; }
  assert_contains "$out" "1 sandboxes live on Daytona v0 and no DAYTONA_API_KEY" || { rm -rf "$t"; return 1; }
  assert_contains "$out" "1 sandboxes live on Daytona v2 and no key for it (DAYTONA_V2_API_KEY or DAYTONA_API_KEY)" || { rm -rf "$t"; return 1; }
  # The owner's one key: DAYTONA_API_KEY alone serves v2, where new sandboxes
  # are made, and reaches v0 for the one v0 sandbox still live.
  printf 'DAYTONA_API_KEY=dtn_secret_v0\n' >"$kf"
  out="$(_dk)"
  assert_contains "$out" "daytona key DAYTONA_API_KEY ($kf) is used for Daytona v2 at https://api.daytona.com: new sandboxes are made there (1 live); it also reaches v0 at https://app.daytona.io/api for the 1 v0 sandboxes still live" || { rm -rf "$t"; return 1; }
  case "$out" in *dtn_secret*|*"live on Daytona"*) echo "doctor printed a key or a false warning: $out"; rm -rf "$t"; return 1 ;; esac
  # The same key pinned to v0: the new ones go there, and the pin is named.
  out="$(CEL_SANDBOX_DAYTONA_API=v0 _dk)"
  assert_contains "$out" "daytona key DAYTONA_API_KEY ($kf) reaches Daytona v0 at https://app.daytona.io/api: new sandboxes are made there (1 live), pinned there by CEL_SANDBOX_DAYTONA_API=v0; it also reaches v2 at https://api.daytona.com for the 1 v2 sandboxes still live" || { rm -rf "$t"; return 1; }
  # A pin to v0 with no v0 key is said, not left to refuse at create.
  printf 'DAYTONA_V2_API_KEY=dtn_secret_v2\n' >"$kf"
  out="$(CEL_SANDBOX_DAYTONA_API=v0 _dk)"
  assert_contains "$out" "daytona: CEL_SANDBOX_DAYTONA_API=v0 pins new sandboxes to v0, which has no DAYTONA_API_KEY - new sandboxes are refused until it is in $kf" || { rm -rf "$t"; return 1; }
  # Both keys: new ones on v2 with its own key, v0 kept for the one still live.
  printf 'DAYTONA_API_KEY=dtn_secret_v0\nDAYTONA_V2_API_KEY="dtn_secret_v2"\n' >"$kf"
  out="$(_dk)"
  assert_contains "$out" "daytona key DAYTONA_V2_API_KEY ($kf) reaches Daytona v2 at https://api.daytona.com: new sandboxes are made there (1 live)" || { rm -rf "$t"; return 1; }
  assert_contains "$out" "daytona key DAYTONA_API_KEY ($kf) reaches Daytona v0 at https://app.daytona.io/api: only the 1 v0 sandboxes still live - keep it until they end" || { rm -rf "$t"; return 1; }
  case "$out" in *dtn_secret*|*"live on Daytona"*) echo "doctor printed a key or a false warning: $out"; rm -rf "$t"; return 1 ;; esac
  # Both keys pinned to v0: the v0 key takes the new ones; the v2 key keeps its sandbox.
  out="$(CEL_SANDBOX_DAYTONA_API=v0 _dk)"
  assert_contains "$out" "daytona key DAYTONA_API_KEY ($kf) reaches Daytona v0 at https://app.daytona.io/api: new sandboxes are made there (1 live), pinned there by CEL_SANDBOX_DAYTONA_API=v0" || { rm -rf "$t"; return 1; }
  assert_contains "$out" "daytona key DAYTONA_V2_API_KEY ($kf) reaches Daytona v2 at https://api.daytona.com: only the 1 v2 sandboxes still live - keep it until they end" || { rm -rf "$t"; return 1; }
  # v2's own key alone: the v0 sandbox still live is warned of.
  printf 'DAYTONA_V2_API_KEY=dtn_secret_v2\n' >"$kf"
  out="$(_dk)"
  assert_contains "$out" "1 sandboxes live on Daytona v0 and no DAYTONA_API_KEY" || { rm -rf "$t"; return 1; }
  # The last line wins, as for the unit: an emptied v2 key falls to the v0 key,
  # which reaches v2 too, so no warning for v2.
  printf "DAYTONA_V2_API_KEY='dtn_secret_v2'\nDAYTONA_API_KEY=dtn_secret_v0\nDAYTONA_V2_API_KEY=\n" >"$kf"
  out="$(_dk)"
  assert_contains "$out" "daytona key DAYTONA_API_KEY ($kf) is used for Daytona v2 at https://api.daytona.com: new sandboxes are made there (1 live)" || { rm -rf "$t"; return 1; }
  case "$out" in *"live on Daytona v2"*) echo "a v2 warning with a key for v2: $out"; rm -rf "$t"; return 1 ;; esac
  # A pin naming neither API is said.
  out="$(CEL_SANDBOX_DAYTONA_API=v9 _dk)"
  assert_contains "$out" "daytona: CEL_SANDBOX_DAYTONA_API=v9 is not v0 or v2" || { rm -rf "$t"; return 1; }
  # A key file that cannot be read is said so, never taken for no key.
  chmod 000 "$kf"
  out="$(_dk)"
  chmod 600 "$kf"
  assert_contains "$out" "daytona: $kf cannot be read" || { rm -rf "$t"; return 1; }
  case "$out" in *"daytona: no key"*) echo "an unreadable key file was taken for no key: $out"; rm -rf "$t"; return 1 ;; esac
  rm -rf "$t"
}

# The old `worker_profiles:` key is still read, and doctor says to rename it.
test_doctor_warns_while_worker_profiles_is_the_key() {
  local T; T="$(mktemp -d)"
  printf 'name: alpha\nworker_profiles:\n  a: { runtime: omp }\n' > "$T/workspace.yaml"
  assert_contains "$(doctor_worker_profiles_line "$T" alpha)" "alpha: workspace.yaml still has worker_profiles: - it is now profiles:" || { rm -rf "$T"; return 1; }
  printf 'name: alpha\nprofiles:\n  a: { runtime: omp }\n' > "$T/workspace.yaml"
  assert_eq "$(doctor_worker_profiles_line "$T" alpha)" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# WORKTREES WHOSE GIT ENTRY IS LOST. A folder whose .git names a record git no longer has keeps all its files, but git
# no longer knows it is a checkout. Doctor names each one once, in every place cel keeps worktrees, with the command
# that re-attaches it in place on its branch (named like the folder, or but for case, as herdr's are), and removes
# nothing; a healthy worktree and a plain clone there are not named.
_doctor_lost_fixture() {
  T="$(mktemp -d)" || return 1
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_REVIEW_DIR="$T/reviews"
  R="$T/ws/repos/widget"
  mkdir -p "$T/ws" "$HOME" "$CEL_REVIEW_DIR"
  git init -q -b main "$R" && printf 'one\n' > "$R/tracked.txt" && git -C "$R" add tracked.txt \
    && git -C "$R" -c user.email=t@t -c user.name=t commit -q -m base && registry_add demo "$T/ws" ""
}
_doctor_lose() { local d; for d in "$@"; do rm -rf -- "$(sed -n 's/^gitdir: //p' "$d/.git")"; done; }
test_doctor_names_each_worktree_whose_git_entry_is_lost_once_with_the_command_that_reattaches_it() {
  local R out d line
  _doctor_lost_fixture || return 1
  local solo="$T/ws/.cel/solo/widget/feat" lane="$T/ws/.cel/solo/widget/lane-docs/widget" \
    review="$CEL_REVIEW_DIR/widget-pr-7" preview="$T/ws/.cel/previews/p1" team="$T/ws/.cel/teams/f/wt/alpha" \
    job="$T/ws/.cel/shared/beta/widget/3/job/review" herdr="$HOME/.herdr/worktrees/widget/cel-9-gamma" \
    healthy="$T/ws/.cel/solo/widget/healthy" clone="$T/ws/.cel/solo/widget/clone"
  git -C "$R" worktree add -q -b feat "$solo" && git -C "$R" worktree add -q -b healthy "$healthy" \
    && git -C "$R" worktree add -q -b team/f/alpha "$team" || { rm -rf "$T"; return 1; }
  for d in "$lane" "$review" "$preview" "$job"; do git -C "$R" worktree add -q --detach "$d" HEAD || { rm -rf "$T"; return 1; }; done
  git -C "$R" pack-refs --all   # feat is read from packed-refs, CEL-9-gamma (made after) from refs/heads
  git -C "$R" worktree add -q -b CEL-9-gamma "$herdr" && git init -q "$clone" || { rm -rf "$T"; return 1; }
  printf 'changed\n' > "$solo/tracked.txt"; printf 'mine\n' > "$solo/unsaved.txt"
  _doctor_lose "$solo" "$lane" "$review" "$preview" "$team" "$job" "$herdr"
  out="$(doctor_lost_entry_lines 2>&1)"
  for d in "$solo" "$lane" "$review" "$preview" "$team" "$job" "$herdr"; do
    assert_eq "$(grep -cF "$d lost its git worktree entry" <<<"$out")" 1 || { echo "$d not named once:"; echo "$out"; rm -rf "$T"; return 1; }
    [ -f "$d/.git" ] || { echo "$d lost its .git file"; rm -rf "$T"; return 1; }
  done
  for d in "$healthy" "$clone"; do
    case "$out" in *"$d "*) echo "$d is named, but its entry is there:"; echo "$out"; rm -rf "$T"; return 1 ;; esac
  done
  local moved="moved since, its files show as changes against the new tip - check git diff before committing)"
  assert_contains "$out" "on its branch feat (if feat $moved: git -C $R worktree add --no-checkout $solo.reattach feat && " || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "on its branch CEL-9-gamma (if CEL-9-gamma $moved: git -C $R worktree add --no-checkout $herdr.reattach CEL-9-gamma && " || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no branch is named widget; if <commit> is not the one its files came from, they show as changes against it - check git diff before committing): git -C $R worktree add --no-checkout --detach $lane.reattach <commit> && " || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$solo/unsaved.txt")" mine || { rm -rf "$T"; return 1; }
  # The command it names re-attaches the folder in place: on its branch, with its changed and untracked files kept.
  line="$(grep -F "$solo lost its git worktree entry" <<<"$out")"
  eval "${line##*before committing): }" >/dev/null 2>&1 || { echo "the command failed: ${line##*before committing): }"; rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$solo" symbolic-ref --short HEAD)" feat || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$solo" status --porcelain | LC_ALL=C sort | tr '\n' ' ')" " M tracked.txt ?? unsaved.txt " || { rm -rf "$T"; return 1; }
  out="$(doctor_lost_entry_lines 2>&1)"
  case "$out" in *"$solo lost"*) echo "named after it was re-attached: $out"; rm -rf "$T"; return 1 ;; esac
  assert_contains "$out" "$herdr lost its git worktree entry" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Each repo's branches are read once, into both the exact and the case-blind index: a lost herdr folder (named in lower
# case) in the first repo is still matched to its branch after a second repo's branches have been read.
test_doctor_matches_a_lost_folder_to_its_branch_but_for_case_in_each_of_two_repos() {
  local R out G a b
  _doctor_lost_fixture || return 1
  G="$T/ws/repos/gadget" a="$HOME/.herdr/worktrees/widget/cel-9-gamma" b="$HOME/.herdr/worktrees/gadget/cel-3-beta"
  git init -q -b main "$G" && git -C "$G" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base \
    && git -C "$R" worktree add -q -b CEL-9-gamma "$a" && git -C "$G" worktree add -q -b CEL-3-beta "$b" || { rm -rf "$T"; return 1; }
  _doctor_lose "$a" "$b"
  out="$(doctor_lost_entry_lines 2>&1)"
  assert_contains "$out" "on its branch CEL-9-gamma (if CEL-9-gamma moved since" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "on its branch CEL-3-beta (if CEL-3-beta moved since" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'lost its git worktree entry' <<<"$out")" 2 || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_doctor_says_when_no_worktree_has_lost_its_git_entry() {
  local R
  _doctor_lost_fixture || return 1
  git -C "$R" worktree add -q -b feat "$T/ws/.cel/solo/widget/feat" || { rm -rf "$T"; return 1; }
  assert_contains "$(doctor_lost_entry_lines 2>&1)" "worktrees: none in the places cel keeps them has lost its git entry" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
