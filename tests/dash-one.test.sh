# shellcheck shell=bash
# ONE DASHBOARD FOR THE BOX: one server reads every workspace, the steward
# ensures it once, doctor names it, the old per-workspace ports are closed,
# and /api/state takes ?ws=<name>.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/dash.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # the steward's servers step is the Rust runtime
source "$CEL_ROOT/tests/lib/ports.sh"

# Two workspaces, each still carrying the port its old per-workspace server
# held; the box config names the dashboard's port.
_do_setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/beta" "$T/inbox" "$T/logs" "$T/home"
  cat >"$T/bin/herdr" <<'EOF'
#!/usr/bin/env bash
printf '{"result":{"agents":[],"workspaces":[],"panes":[]}}'
EOF
  cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '[]'
EOF
  printf '#!/usr/bin/env bash\nexit 1\n' >"$T/bin/tailscale"
  chmod +x "$T/bin/herdr" "$T/bin/gh" "$T/bin/tailscale"
  # `cel dash` starts the server on the port its config names: reserved ones
  port_reserve PA || return 1; port_reserve PB || return 1
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_DASH_LOG_DIR="$T/logs" \
    CEL_CONFIG_FILE="$T/config.yaml" PATH="$T/bin:$PATH"
  printf 'dash:\n  host: 127.0.0.1\n  port: %s\n' "$PA" >"$CEL_CONFIG_FILE"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" >"$CEL_REGISTRY"
  printf 'name: alpha\ndash: {port: %s}\n' "$PA" >"$T/alpha/workspace.yaml"
  printf 'name: beta\ndash: {port: %s}\n' "$PB" >"$T/beta/workspace.yaml"
}

# every dash server started from this fixture, found by its own config
_do_servers() {
  local pid
  for pid in $(pgrep -f 'tools/dash/server\.mjs' 2>/dev/null || true); do
    tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | grep -q "^CEL_DASH_CONFIG=.*$T/alpha" && printf '%s\n' "$pid"
  done
  return 0
}

_do_down() {
  local pid
  for pid in $(_do_servers); do kill "$pid" 2>/dev/null || true; done
  rm -rf "$T"
}

test_dash_one_ensure_starts_exactly_one_server_for_every_workspace() {
  _do_setup
  "$CEL_ROOT/bin/cel" dash --ensure >/dev/null 2>&1 || { echo "ensure failed: $(cat "$T"/logs/* 2>/dev/null)"; _do_down; return 1; }
  "$CEL_ROOT/bin/cel" dash --ensure >/dev/null 2>&1
  assert_eq "$(_do_servers | grep -c .)" "1"
  # on the first workspace's port, carrying both
  assert_eq "$(curl -sf "http://127.0.0.1:$PA/api/state" | jq -r '.workspaces | join(",")')" "alpha,beta"
  _do_down
}

# The old per-workspace ports are retired - nothing listens on them.
test_dash_one_old_ports_are_closed() {
  _do_setup
  "$CEL_ROOT/bin/cel" dash --ensure >/dev/null 2>&1
  sleep 1
  if ! _dash_port_free 127.0.0.1 "$PB"; then echo "old port $PB still answers"; _do_down; return 1; fi
  _do_down
}

# /classic serves the classic page for one release beside the app at /.
test_dash_one_classic_is_served_beside_the_app() {
  _do_setup
  "$CEL_ROOT/bin/cel" dash --ensure >/dev/null 2>&1
  assert_contains "$(curl -s -m 3 "http://127.0.0.1:$PA/classic?ws=beta")" 'src="/v2.js"'
  assert_contains "$(curl -s -m 3 "http://127.0.0.1:$PA/")" 'id="root"'
  assert_eq "$(curl -sf "http://127.0.0.1:$PA/api/state?ws=beta" | jq -r .workspace)" "beta"
  _do_down
}

test_dash_one_box_config_port_wins_else_7770() {
  _do_setup
  printf 'dash:\n  host: 127.0.0.1\n  port: 4242\n' >"$CEL_CONFIG_FILE"
  assert_eq "$(dash_port)" "4242"
  rm -f "$CEL_CONFIG_FILE"
  # a workspace's own dash.port no longer counts
  assert_eq "$(dash_port)" "7770"
  rm -rf "$T"
}

# A workspace.yaml still setting dash.port is named once by doctor.
test_dash_one_doctor_warns_on_a_workspace_dash_port() {
  _do_setup
  local out; out="$(dash_workspace_port_warning)"
  assert_contains "$out" "alpha"
  assert_contains "$out" "dash.port"
  rm -rf "$T"
}

# The steward ensures THE dashboard, once - never one per workspace. The
# servers step is native (rust/crates/cel-steward/src/steps/servers.rs): the
# dash and pages commands are stubbed in its bridge shell, and an expired
# public share is swept while an unexpired one stays.
test_dash_one_steward_ensures_one_dashboard_not_one_per_workspace() {
  _do_setup
  local pub="$T/pages-public"
  mkdir -p "$pub/old" "$pub/new"
  printf '{"expires":"2020-01-01T00:00:00Z"}\n' >"$pub/old/.share.json"
  printf '{"expires":"2999-01-01T00:00:00Z"}\n' >"$pub/new/.share.json"
  printf 'cmd_dash() { printf "%%s\\n" "$*" >>"%s/dash.calls"; }\ncmd_pages() { :; }\n' "$T" >"$T/stubs.sh"
  CEL_BRIDGE_TEST_STUBS="$T/stubs.sh" CEL_PAGES_PUBLIC_ROOT="$pub" CEL_STEWARD_STATE="$T/steward" \
    "$CEL_ROOT/bin/cel" steward --step servers >/dev/null 2>&1
  assert_eq "$(cat "$T/dash.calls")" "--ensure"
  [ ! -e "$pub/old" ] || { echo "an expired public share was kept"; rm -rf "$T"; return 1; }
  [ -e "$pub/new" ] || { echo "an unexpired public share was swept"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_dash_one_doctor_reports_the_single_dashboard() {
  _do_setup
  assert_contains "$(dash_doctor_line)" "dashboard: one for the box, http://127.0.0.1:$PA - DOWN"
  "$CEL_ROOT/bin/cel" dash --ensure >/dev/null 2>&1
  local out; out="$(dash_doctor_line)"
  assert_contains "$out" "dashboard: one for the box, http://127.0.0.1:$PA - up"
  _do_down
}

test_dash_one_refuses_the_old_workspace_flag() {
  local out rc=0
  out="$("$CEL_ROOT/bin/cel" dash --workspace beta --ensure 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "expected a refusal: $out"; return 1; }
  assert_contains "$out" "one dashboard for the box"
}
