# shellcheck shell=bash
# The scratch dashboard that tests/lib/dash-speed.mjs measures. Sourced by a suite
# (tests/dash-speed.test.sh) after tests/lib/fake-units.sh and tests/lib/rt-fixture.sh,
# because a decision answer needs the cel-dash unit's fake systemd and the runtime.
#
# Every read the screens make of the box is a fixture (the roster, gh, the fleet,
# quota, the gateway pools, the backlog), so a run reads the same on any box. The
# decisions are real `cel decide` records with options, answered through the real
# cel. The server is the one a box runs, from the checkout it is given.
#
#   dash_speed_fixture <dir> <port>   lays the fixture out under <dir>, and writes
#                                     <dir>/serve, which starts or stops the server:
#                                       <dir>/serve restart <checkout>
#                                       <dir>/serve stop
#   Never the owner's live dashboard (7770) or pages: the port is the caller's own.
dash_speed_fixture() {
  local dir="$1" port="$2" ctx
  [ "$port" != 7770 ] || { echo "dash_speed_fixture: refusing the live dashboard's port 7770" >&2; return 1; }
  mkdir -p "$dir/bin" "$dir/alpha" "$dir/bundle" "$dir/inbox" "$dir/home" "$dir/state"
  printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[],\"workspaces\":[],\"panes\":[]}}'" > "$dir/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$dir/bin/gh"
  chmod +x "$dir/bin/herdr" "$dir/bin/gh"
  fake_units_install "$dir/bin" "$dir/units"
  # the cel of this checkout, with the box's own reads answered by fixtures
  cat > "$dir/bin/cel" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/cel.log"
case "\$1 \$2" in
  "pr approvals") printf '[]'; exit 0 ;;
  "gateway pools") printf '%s' '{"set":true,"ok":true,"applied":true,"accounts":[],"workspaces":[],"pools":[{"name":"work","accounts":[]}],"faults":[],"warnings":[]}'; exit 0 ;;
esac
case "\$1" in
  fleet) printf '%s' '{"workspaces":[{"name":"alpha","units":[{"name":"widget","mode":"solo","repos":["widget"],"solo_worktrees":3}],"orchestrators":[{"name":"widget-orch","ws":"alpha","product":"widget","model":"gw/claude-opus","since":1795000000,"unread":2}]}],"box":{"total_mb":8192,"used_pct":40,"agents_rss_mb":1024}}'; exit 0 ;;
  quota) printf '%s' '{"subscriptions":[]}'; exit 0 ;;
  backlog) printf '%s' '[{"id":"b1","product":"widget","title":"first item","status":"ready","rank":1}]'; exit 0 ;;
esac
exec "\$DASH_SPEED_CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$dir/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  bundle: {path: "%s/bundle"}\n' "$dir" "$dir" > "$dir/registry.yaml"
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n' > "$dir/alpha/workspace.yaml"
  printf 'name: bundle\n' > "$dir/bundle/workspace.yaml"
  printf '{"ts":"%s","load":1.5,"mem_pct":40,"swap_pct":2,"panes":[]}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$dir/state/samples.jsonl"
  cat > "$dir/speed.env" <<EOF
export HOME="$dir/home"
export PATH="$dir/bin:$PATH"
export CEL_REGISTRY="$dir/registry.yaml"
export CEL_INBOX_DIR="$dir/inbox"
export CEL_DASH_STATE_DIR="$dir/state"
export CEL_DASH_CEL="$dir/bin/cel"
export CEL_SAMPLES_FILE="$dir/state/samples.jsonl"
export CEL_REX_STATE="$dir/rex"
export CEL_DASH_CONFIG='{"name":"alpha","wsdir":"$dir/alpha","host":"127.0.0.1","port":$port,"repos":[{"name":"widget","slug":"alpha/widget"}],"services":[]}'
export DASH_SPEED_CEL_ROOT="$CEL_ROOT"
export DASH_SPEED_PORT="$port"
export DASH_SPEED_DIR="$dir"
EOF
  # the decisions: real records with options, so the decision buttons can be pressed
  ctx="The widget build broke after the alpha merge and the beta release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, beta slips."
  local t
  # shellcheck disable=SC1091
  . "$dir/speed.env"
  for t in "pick a style" "pick a release date" "pick a cache policy"; do
    CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$ctx" \
      --title "$t" --option "flat::quick" --option "glossy::pretty" --recommend 2 >/dev/null 2>&1 || return 1
  done
  cat > "$dir/serve" <<EOF
#!/usr/bin/env bash
# restart <checkout>: stop the scratch server, start <checkout>'s; stop: stop it
set -eu
. "$dir/speed.env"
[ "\$1" = stop ] || [ "\$1" = restart ] || { echo "usage: serve restart <checkout> | stop" >&2; exit 2; }
. "$CEL_ROOT/tests/lib/fake-units.sh"
. "$CEL_ROOT/tests/lib/dash-speed-fixture.sh"
if [ "\$1" = restart ]; then dash_speed_start "\$2" "$dir" "$port"; else dash_speed_stop "$dir"; fi
EOF
  chmod +x "$dir/serve"
}
# Starts <checkout>'s dashboard on the fixture's port and waits for it to answer.
dash_speed_start() { # <checkout> <dir> <port>
  local checkout="$1" dir="$2" port="$3" i
  dash_speed_stop "$dir"
  setsid node "$checkout/tools/dash/server.mjs" > "$dir/dash.log" 2>&1 &
  echo $! > "$dir/dash.pid"
  for i in $(seq 1 120); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$port/api/session" && break
    sleep 0.25
  done
  curl -sf -m 1 -o /dev/null "http://127.0.0.1:$port/api/session" || { echo "dash_speed_start: the server did not answer on $port" >&2; return 1; }
  # the cel-dash unit is this server's, so a decision answer is taken from it
  fake_unit "$dir/units" cel-dash.service "$(cat "$dir/dash.pid")"
}
# Stops the dashboard started by dash_speed_start, and everything it started.
dash_speed_stop() { # <dir>
  local dir="$1" pid
  [ -f "$dir/dash.pid" ] || return 0
  pid="$(cat "$dir/dash.pid")"
  kill -TERM -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -f "$dir/dash.pid"
}
