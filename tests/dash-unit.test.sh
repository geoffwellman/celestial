# shellcheck shell=bash
# The dashboard runs as an installed user unit, cel-dash.service: a `setsid`
# child of the steward's oneshot unit stays in its cgroup and dies when the
# tick ends. systemctl is a stub that logs argv
# and, on start/restart, brings up a fake server - the live manager is never
# touched. The fake names the commit it serves the way $T/served says: by
# /api/version ("api <sha>"), or only by its page's build line ("page <sha>"),
# as a server from before that endpoint does.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/dash.sh"
source "$CEL_ROOT/tests/lib/ports.sh"

_du_setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/units" "$T/logs" "$T/root/bin"
  # the unit's port is named before its server starts: a reserved one
  port_reserve PORT || return 1
  # the forked path would run this; if it ever does, the test sees it
  printf '#!/usr/bin/env bash\necho forked >>"%s/forked"\n' "$T" >"$T/root/bin/cel"
  chmod +x "$T/root/bin/cel"
  cat >"$T/bin/systemctl" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DU_LOG"
case "$*" in
  *start\ cel-dash.service*|*restart\ cel-dash.service*)
    python3 -c '
import http.server,json,sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        try: kind,sha=open(sys.argv[2]).read().split()
        except Exception: kind,sha="",""
        if s.path=="/api/version" and kind!="api":
            s.send_response(404);s.end_headers();return
        body=b"{}"
        if s.path=="/api/version": body=json.dumps({"commit":sha}).encode()
        elif s.path=="/" and kind=="page": body=("<meta name=\"cel-build\" content=\"v0.5.0+303 %s\">"%sha).encode()
        s.send_response(200);s.end_headers();s.wfile.write(body)
    def log_message(*a): pass
http.server.HTTPServer(("127.0.0.1",int(sys.argv[1])),H).serve_forever()' "$DU_PORT" "$DU_SERVED" >/dev/null 2>&1 &
    echo $! >"$DU_PID" ;;
  *is-active*) cat "$DU_ACTIVE" 2>/dev/null || echo inactive ;;
  *is-enabled*) [ ! -e "$DU_ACTIVE.disabled" ] || { echo disabled; exit 1; }; echo enabled ;;
esac
exit 0
S
  chmod +x "$T/bin/systemctl"
  # by default the fake serves this checkout's commit - the installed one
  printf 'api %s\n' "$(git -C "$CEL_ROOT" rev-parse HEAD)" >"$T/served"
  # never the box's config or registry: the doctor line reads the dash port
  # from one and the unit's workdir from the other
  printf 'dash:\n  port: %s\n  host: 127.0.0.1\n' "$PORT" >"$T/config.yaml"
  printf 'workspaces: {}\n' >"$T/registry.yaml"
  export DU_LOG="$T/log" DU_PORT="$PORT" DU_PID="$T/srv.pid" DU_ACTIVE="$T/active" DU_SERVED="$T/served" \
    CEL_SYSTEMD_DIR="$T/units" CEL_DASH_LOG_DIR="$T/logs" CEL_ROOT_SAVED="$CEL_ROOT" \
    CEL_CONFIG_FILE="$T/config.yaml" CEL_REGISTRY="$T/registry.yaml" \
    PATH="$T/bin:$PATH"
}

_du_down() {
  [ -f "$T/srv.pid" ] && kill "$(cat "$T/srv.pid")" 2>/dev/null || true
  rm -rf "$T"
}

test_dash_unit_runs_cel_dash_with_path_workdir_restart_and_log() {
  _du_setup
  local u; u="$(dash_unit_text 7770 100.64.0.9 /srv/alpha "$T/logs/dash.log")"
  assert_contains "$u" "ExecStart=$CEL_ROOT/bin/cel dash --port 7770 --host 100.64.0.9"
  assert_contains "$u" "Restart=on-failure"
  assert_contains "$u" "WorkingDirectory=/srv/alpha"
  assert_contains "$u" "Environment=\"PATH=$HOME/.local/share/mise/shims:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin\""
  # fixed, not the caller's: the steward and a shell must write the same file
  local u2; u2="$(PATH="/elsewhere:$PATH" dash_unit_text 7770 100.64.0.9 /srv/alpha "$T/logs/dash.log")"
  assert_eq "$u2" "$u"
  assert_contains "$u" "StandardOutput=append:$T/logs/dash.log"
  assert_contains "$u" "WantedBy=default.target"
  _du_down
}

test_dash_ensure_starts_the_unit_not_a_fork() {
  _du_setup
  local out rc=0
  out="$(_dash_ensure "$PORT" 127.0.0.1 2>&1)" || rc=$?
  assert_eq "$rc" "0"
  assert_contains "$out" "started on $PORT"
  [ -f "$T/units/cel-dash.service" ] || { echo "unit not installed"; _du_down; return 1; }
  assert_contains "$(cat "$T/units/cel-dash.service")" "--port $PORT"
  assert_contains "$(cat "$DU_LOG")" "--user daemon-reload"
  assert_contains "$(cat "$DU_LOG")" "start cel-dash.service"
  [ ! -e "$T/forked" ] || { echo "ensure forked a server"; _du_down; return 1; }
  _du_down
}

# THE STEWARD ENSURES THE DASHBOARD EVERY TICK. `systemctl enable` reloads the user manager even when it changes
# nothing, and a reload starts every waiting timer's OnActiveSec again: gc ran twice within 30 seconds. So a tick that
# finds the unit as it should be reloads nothing, and one that finds it disabled still enables it.
test_dash_and_pages_ensured_again_reload_nothing() {
  _du_setup
  local log="$T/logs/pages.log"
  # shellcheck source=lib/pages.sh
  source "$CEL_ROOT/lib/pages.sh"
  _dash_unit_install "$PORT" 127.0.0.1 "$T/logs/dash.log"
  _pages_unit_install cel-pages "$log"
  assert_contains "$(cat "$DU_LOG")" "--user enable cel-dash.service" || { _du_down; return 1; }
  assert_contains "$(cat "$DU_LOG")" "--user enable cel-pages.service" || { _du_down; return 1; }
  : >"$DU_LOG"; _DASH_UNIT_CHANGED=0
  _dash_unit_install "$PORT" 127.0.0.1 "$T/logs/dash.log"
  _pages_unit_install cel-pages "$log"
  ! grep -E 'daemon-reload| enable ' "$DU_LOG" || { echo "a second ensure reloaded the manager"; _du_down; return 1; }
  : >"$DU_ACTIVE.disabled"
  _dash_unit_install "$PORT" 127.0.0.1 "$T/logs/dash.log"
  _pages_unit_install cel-pages "$log"
  assert_contains "$(cat "$DU_LOG")" "--user enable cel-dash.service" || { _du_down; return 1; }
  assert_contains "$(cat "$DU_LOG")" "--user enable cel-pages.service" || { _du_down; return 1; }
  _du_down
}

test_dash_restart_restarts_the_unit_and_keeps_the_port_wait() {
  _du_setup
  local out rc=0
  out="$(CEL_DASH_PORT_WAIT_S=2 _dash_restart "$PORT" 127.0.0.1 2>&1)" || rc=$?
  assert_eq "$rc" "0" || { echo "$out"; _du_down; return 1; }
  assert_contains "$(cat "$DU_LOG")" "--user stop cel-dash.service"
  assert_contains "$(cat "$DU_LOG")" "start cel-dash.service"
  assert_contains "$out" "dash serves the installed commit $(git -C "$CEL_ROOT" rev-parse HEAD | cut -c1-12)" || { _du_down; return 1; }
  [ ! -e "$T/forked" ] || { echo "restart forked a server"; _du_down; return 1; }
  _du_down
}

# AN ANSWERING PORT IS NOT A RESTART. A dashboard that comes back on another
# commit - its unit still runs an old plane, or the old server never let go -
# fails the restart, naming what it serves and what is installed, so cel update
# can tell root instead of calling it done.
test_dash_restart_fails_when_the_dashboard_serves_another_commit() {
  _du_setup
  local out rc=0 want
  want="$(git -C "$CEL_ROOT" rev-parse HEAD)"
  printf 'api 685e4ed2a1b2c3d4e5f60718293a4b5c6d7e8f90\n' >"$T/served"
  out="$(CEL_DASH_PORT_WAIT_S=2 _dash_restart "$PORT" 127.0.0.1 2>&1)" || rc=$?
  assert_eq "$rc" "1" || { echo "$out"; _du_down; return 1; }
  assert_contains "$out" "dash: restarted, but it serves 685e4ed2a1b2 - the installed plane is ${want:0:12}" || { _du_down; return 1; }
  # a server from before /api/version is named by its page's build line
  printf 'page 685e4ed\n' >"$T/served"
  rc=0; out="$(CEL_DASH_PORT_WAIT_S=2 _dash_restart "$PORT" 127.0.0.1 2>&1)" || rc=$?
  assert_eq "$rc" "1" || { echo "$out"; _du_down; return 1; }
  assert_contains "$out" "it serves 685e4ed - the installed plane is ${want:0:12}" || { _du_down; return 1; }
  _du_down
}

test_dash_doctor_names_the_unit_state() {
  _du_setup
  echo active >"$DU_ACTIVE"
  local out; out="$(dash_doctor_line)"
  assert_contains "$out" "cel-dash.service: active, enabled"
  _du_down
}

# Doctor names a dashboard that is up on another commit than the installed
# one - both commits - and says nothing when it serves the installed one.
test_dash_doctor_flags_a_dashboard_serving_another_commit() {
  _du_setup
  local out want
  want="$(git -C "$CEL_ROOT" rev-parse HEAD)"
  systemctl --user start cel-dash.service
  for _ in $(seq 1 50); do _dash_answers 127.0.0.1 "$PORT" && break; sleep 0.1; done
  out="$(dash_doctor_line 2>&1)"
  assert_contains "$out" "dashboard: one for the box, http://127.0.0.1:$PORT - up" || { _du_down; return 1; }
  case "$out" in *serving*) echo "flagged the installed commit: $out"; _du_down; return 1 ;; esac
  printf 'api 685e4ed2a1b2c3d4e5f60718293a4b5c6d7e8f90\n' >"$T/served"
  out="$(dash_doctor_line 2>&1)"
  assert_contains "$out" "dashboard: serving 685e4ed2a1b2, the installed plane is ${want:0:12} - restart it: cel dash --restart" || { _du_down; return 1; }
  # the build line, from a dashboard older than /api/version
  printf 'page 685e4ed\n' >"$T/served"
  out="$(dash_doctor_line 2>&1)"
  assert_contains "$out" "dashboard: serving 685e4ed, the installed plane is ${want:0:12}" || { _du_down; return 1; }
  _du_down
}

# The pages server is an installed, enabled user unit like cel-dash, for the
# same reason; a transient unit would die with the user manager.
test_pages_ensure_installs_an_enabled_unit_not_a_transient_one() {
  _du_setup
  source "$CEL_ROOT/lib/pages.sh"
  cat >"$T/bin/systemctl" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DU_LOG"
case "$*" in
  *start\ cel-pages.service*)
    python3 -m http.server --bind 127.0.0.1 "$DU_PORT" >/dev/null 2>&1 &
    echo $! >"$DU_PID" ;;
esac
exit 0
S
  chmod +x "$T/bin/systemctl"
  local out rc=0
  out="$(CEL_PAGES_PORT="$PORT" CEL_PAGES_HOST=127.0.0.1 CEL_PAGES_LOG_DIR="$T/logs" _pages_ensure 0 2>&1)" || rc=$?
  assert_eq "$rc" "0"
  assert_contains "$(cat "$DU_LOG")" "--user enable cel-pages.service"
  local u; u="$(cat "$T/units/cel-pages.service")"
  assert_contains "$u" "ExecStart=$CEL_ROOT/bin/cel pages"
  assert_contains "$u" "Restart=on-failure"
  assert_contains "$u" "Environment=\"CEL_PAGES_PORT=$PORT\""
  assert_contains "$u" "WantedBy=default.target"
  # a live TRANSIENT cel-pages from an older install would shadow the new
  # file: stopped before the first install
  local stop_line en_line
  stop_line="$(grep -n -- '--user stop cel-pages.service' "$DU_LOG" | head -1 | cut -d: -f1)"
  en_line="$(grep -n -- '--user enable cel-pages.service' "$DU_LOG" | head -1 | cut -d: -f1)"
  [ -n "$stop_line" ] && [ "$stop_line" -lt "$en_line" ] || { echo "transient unit not stopped first"; cat "$DU_LOG"; _du_down; return 1; }
  _du_down
}

# A carried CEL_PAGES_* value is ONE directive whatever it holds: quotes,
# backslashes, a % (a systemd specifier) and a newline are escaped rather than
# closing the quote, expanding, or starting a directive of their own.
test_pages_unit_escapes_the_environment_it_carries() {
  source "$CEL_ROOT/lib/pages.sh"
  export CEL_PAGES_TITLE='a "q" b\c 50% x'$'\n''ExecStartPre=/bin/false'
  local u; u="$(pages_unit_text /tmp/pages.log)"
  unset CEL_PAGES_TITLE
  assert_contains "$u" 'Environment="CEL_PAGES_TITLE=a \"q\" b\\c 50%% x\nExecStartPre=/bin/false"'
  ! printf '%s\n' "$u" | grep -q '^ExecStartPre=' || { echo "the value started a directive of its own"; return 1; }
}

# A changed unit (dash.port moved) on an ACTIVE service: `start` is a no-op,
# so the old server kept the old port and every tick said "did not come up".
test_dash_ensure_restarts_an_active_unit_whose_file_changed() {
  _du_setup
  echo active >"$DU_ACTIVE"
  printf 'old unit\n' >"$T/units/cel-dash.service"
  local rc=0
  _dash_ensure "$PORT" 127.0.0.1 >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0"
  assert_contains "$(cat "$DU_LOG")" "--user restart cel-dash.service"
  _du_down
}

# ONLY THE INSTALLED PLANE WRITES THE BOX'S UNITS: from any other checkout a
# changed dash or pages unit is left as it is and the refusal said - the
# text would name that checkout's cel - and ensure starts the box's own unit.
test_a_non_installed_checkout_leaves_the_dash_and_pages_units_alone() {
  _du_setup
  source "$CEL_ROOT/lib/pages.sh"
  export CEL_INSTALLED_ROOT="$T/plane"
  printf 'old dash\n' >"$T/units/cel-dash.service"
  printf 'old pages\n' >"$T/units/cel-pages.service"
  local out rc=0
  out="$(_dash_ensure "$PORT" 127.0.0.1 2>&1)" || rc=$?
  assert_eq "$rc" "0" || { _du_down; return 1; }
  assert_contains "$out" "not rewriting cel-dash.service from a non-installed checkout ($CEL_ROOT)" || { _du_down; return 1; }
  assert_contains "$(cat "$DU_LOG")" "start cel-dash.service" || { _du_down; return 1; }
  rc=0; out="$(_pages_unit_install cel-pages "$T/logs/pages.log" 2>&1)" || rc=$?
  assert_eq "$rc" "1" || { _du_down; return 1; }
  assert_contains "$out" "not rewriting cel-pages.service from a non-installed checkout ($CEL_ROOT)" || { _du_down; return 1; }
  assert_eq "$(cat "$T/units/cel-dash.service")" "old dash" || { _du_down; return 1; }
  assert_eq "$(cat "$T/units/cel-pages.service")" "old pages" || { _du_down; return 1; }
  ! grep -q 'daemon-reload' "$DU_LOG" || { echo "reloaded a unit it did not write"; _du_down; return 1; }
  _du_down
}
