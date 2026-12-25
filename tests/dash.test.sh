# shellcheck shell=bash
# The dashboard's REVERSE PROXY. Operators reach this box over the tailnet,
# and every dev server and every `try` preview listens on
# 127.0.0.1 - unreachable from there. The dash already binds the tailnet IP,
# so it forwards /svc/<port>/… to loopback, and only for ports that belong to
# a service or a preview this workspace knows about.
#
# Everything here runs against a fixture root: a stub `cel` that answers
# `services --json`, and a python server standing in for the dev server.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/ports.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install # `cel inbox export|cursors` are the Rust runtime (lib/rt.sh), which the box stand-in passes those verbs to

# the stand-in dev server: <dir> served on a port of its own; sets UP, UP_PID
_dash_upstream() { # <dir>
  python3 "$CEL_ROOT/tests/lib/http-serve.py" "$1/.port" "$1" &
  UP_PID=$!
  UP="$(port_wait "$1/.port" "$UP_PID")"
}

_dash_boot() { # <allowed-port>
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/ws" "$T/inbox"
  # the port this workspace admits is baked into the stub at write time
  cat >"$T/bin/cel" <<EOF
#!/usr/bin/env bash
case "\$1" in
  services) printf '[{"name":"builder","port":$1,"state":"up","kind":"declared"}]\n' ;;
  *) printf '{}\n' ;;
esac
EOF
  chmod +x "$T/bin/cel"
  cat >"$T/bin/herdr" <<'EOF'
#!/usr/bin/env bash
printf '{"result":{"agents":[],"workspaces":[],"panes":[]}}'
EOF
  cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '[]'
EOF
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  mkdir -p "$T/root/bin" "$T/root/tools"
  cp -r "$CEL_ROOT/tools/dash" "$CEL_ROOT/tools/bots" "$CEL_ROOT/tools/drive" "$T/root/tools/"
  cp "$CEL_ROOT/tools/http-security.mjs" "$CEL_ROOT/tools/under-suite.mjs" "$T/root/tools/"
  # the suite seam (port 0) is honoured under this checkout's own tests/run.sh
  ln -s "$CEL_ROOT/tests" "$T/root/tests"
  cp "$T/bin/cel" "$T/root/bin/cel"
  CEL_ROOT="$T/root" CEL_INBOX_DIR="$T/inbox" _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/ws\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" \
    "$T/bin:$PATH" "$T/root/tools/dash/server.mjs" || return 1
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}

_dash_shutdown() {
  _dash_stop_group "${DASH_PID:-}"
  [ -n "${UP_PID:-}" ] && kill "$UP_PID" 2>/dev/null
  rm -rf "$T"
}

# The body and the upstream's own headers arrive intact: a proxy that rewrote
# either would break exactly the dev servers it exists to carry.
test_dash_proxies_a_known_service_port() {
  local d; d="$(mktemp -d)"
  printf 'hello from the builder' > "$d/x.txt"
  _dash_upstream "$d" || { rm -rf "$d"; return 1; }
  _dash_boot "$UP"
  local out; out="$(curl -sf -H "x-cel-csrf: $TOKEN" "http://127.0.0.1:$DASH_PORT/svc/$UP/x.txt" -D "$d/hdr")"
  assert_contains "$out" "hello from the builder"
  assert_contains "$(tr 'A-Z' 'a-z' < "$d/hdr")" "content-type: text/plain"
  rm -rf "$d"
  _dash_shutdown
}

# Only declared ports. A tailnet neighbour must not be able to browse this
# box's loopback by guessing numbers.
test_dash_refuses_an_unknown_port() {
  # declared but never listened on: the refusal comes before any connect
  _dash_boot 9110
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "x-cel-csrf: $TOKEN" \
    "http://127.0.0.1:$DASH_PORT/svc/9111/x")"
  assert_eq "$code" 404
  _dash_shutdown
}

# ...and only with the dash's own control token, the same one its control
# endpoints require.
test_dash_proxy_refuses_a_request_without_the_control_token() {
  _dash_boot 9110
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/svc/9110/x")"
  assert_eq "$code" 403
  _dash_shutdown
}

# HMR is the reason previews are worth reaching at all: a dev server that
# cannot upgrade is a page that never reloads. The upstream here is a raw
# socket that answers 101 and echoes, so the test proves the tunnel, not a
# WebSocket library.
test_dash_proxy_round_trips_a_websocket_upgrade() {
  local d; d="$(mktemp -d)"
  node -e '
const net = require("node:net");
const up = net.createServer((s) => {
  let seen = "";
  s.on("data", (b) => {
    seen += b.toString("latin1");
    if (seen.includes("\r\n\r\n") && !s.upgraded) {
      s.upgraded = true;
      s.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n");
      const rest = seen.split("\r\n\r\n")[1];
      if (rest) s.write(rest);
    } else if (s.upgraded) s.write(b);
  });
});
up.listen(0, "127.0.0.1", () => require("node:fs").writeFileSync(process.argv[1], String(up.address().port)));
' "$d/port" &
  UP_PID=$!
  local up; up="$(port_wait "$d/port" "$UP_PID")" || { rm -rf "$d"; return 1; }
  rm -rf "$d"
  _dash_boot "$up"
  local out
  out="$(UP="$up" DASH="$DASH_PORT" TOK="$TOKEN" node -e '
const net = require("node:net");
const c = net.connect(Number(process.env.DASH), "127.0.0.1", () => {
  c.write("GET /svc/" + process.env.UP + "/ws HTTP/1.1\r\nHost: 127.0.0.1:" + process.env.DASH +
    "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nx-cel-csrf: " + process.env.TOK + "\r\n\r\n");
  setTimeout(() => c.write("one-frame"), 300);
});
let got = "";
c.on("data", (b) => {
  got += b.toString("latin1");
  if (got.includes("one-frame")) {
    console.log(got.split("\r\n")[0] + " echoed one-frame");
    process.exit(0);
  }
});
setTimeout(() => { console.log("no upgrade: " + got); process.exit(1); }, 5000);
')"
  assert_contains "$out" "101"
  assert_contains "$out" "echoed one-frame"
  _dash_shutdown
}

# A TOKEN IN A URL IS A TOKEN IN A LOG. The proxy takes its control token as a
# query parameter because a browser cannot set a header on a plain navigation
# - so the query form is exchanged for a scoped cookie and bounced once to the
# same path without it, and the request line is redacted on its way to the log
# either way.
test_dash_proxy_never_logs_the_control_token() {
  local d; d="$(mktemp -d)"
  printf 'hello from the builder' > "$d/x.txt"
  _dash_upstream "$d" || { rm -rf "$d"; return 1; }
  local up="$UP"
  _dash_boot "$up"
  # the query form bounces once, hands back the cookie, and drops the token
  local hdr; hdr="$(curl -s -D - -o /dev/null "http://127.0.0.1:$DASH_PORT/svc/$up/x.txt?cel_token=$TOKEN")"
  assert_contains "$hdr" "302"
  assert_contains "$(tr 'A-Z' 'a-z' <<<"$hdr")" "location: /svc/$up/x.txt"
  case "$hdr" in *"$TOKEN"*) ;; *) echo 'the bounce did not hand back the token as a cookie'; rm -rf "$d"; _dash_shutdown; return 1;; esac
  case "$(printf '%s' "$hdr" | grep -i '^location:' || true)" in *cel_token*) echo 'the redirect target still carries the token'; rm -rf "$d"; _dash_shutdown; return 1;; esac
  # following it with the cookie alone fetches the service
  local body; body="$(curl -sf -b "cel_svc_token=$TOKEN" "http://127.0.0.1:$DASH_PORT/svc/$up/x.txt")"
  assert_contains "$body" "hello from the builder"
  # NOTHING the server logged may contain the token, and the parameter is
  # visibly redacted rather than silently dropped
  sleep 0.5
  case "$(cat "$T/dash.log")" in *"$TOKEN"*) echo 'the control token reached the log'; rm -rf "$d"; _dash_shutdown; return 1;; esac
  assert_contains "$(cat "$T/dash.log")" "cel_token=REDACTED"
  rm -rf "$d"
  _dash_shutdown
}

# --- box material is drawn once ---------------------------------------------
# Box-level rows (box services, subscriptions) belong to the box, not to a
# workspace: one Box panel, never repeated in a workspace's services list.
#
# Two workspaces, two box services (one tagged with the one-day "host" value) and
# one workspace service, so the partition is visible in one fixture.
_dash_box_boot() { # <this-workspace>
  local me="$1"
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/beta" "$T/inbox"
  export DASH_REAL_CEL="$CEL_ROOT/bin/cel"
  cat >"$T/bin/cel" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  services) printf '%s\n' '[{"name":"builder","port":5173,"state":"up","kind":"declared","workspace":"alpha"},{"name":"cel-auth-broker","port":47311,"state":"healthy","kind":"box","workspace":"box"},{"name":"cel-gateway","port":47312,"state":"healthy","kind":"host","workspace":"host"}]' ;;
  quota) printf '%s\n' '{"subscriptions":[{"provider":"claude","account":"acct-A","label":"acct-A","source":"cliproxy","windows":[{"name":"5h","scope":null,"used_pct":12,"resets_at":"2026-09-18T09:00:00Z"},{"name":"7d","scope":"Fable","used_pct":59,"resets_at":"2026-09-19T19:00:00Z"}],"extra":{"state":"enabled","reason":""}},{"provider":"codex","account":"acct-B","label":"acct-B","source":"omp","windows":[{"name":"7d","scope":null,"used_pct":3,"resets_at":null}],"extra":{"state":"enabled","reason":""}}],"balances":[]}' ;;
  gateway) [ "$2" = panel ] && printf '%s\n' '{"url":"http://127.0.0.1:47411/management.html","ssh":"ssh -L 47411:127.0.0.1:47411 box"}' ;;
  inbox) case "$2" in export|cursors) exec "$DASH_REAL_CEL" "$@" ;; *) printf '{}\n' ;; esac ;;
  *) printf '{}\n' ;;
esac
EOF
  chmod +x "$T/bin/cel"
  cat >"$T/bin/herdr" <<'EOF'
#!/usr/bin/env bash
printf '{"result":{"agents":[],"workspaces":[],"panes":[]}}'
EOF
  cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '[]'
EOF
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  export CEL_REGISTRY="$T/registry.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" >"$CEL_REGISTRY"
  printf 'name: alpha\ndash: {port: 7770}\n' >"$T/alpha/workspace.yaml"
  printf 'name: beta\ndash: {port: 7771}\n' >"$T/beta/workspace.yaml"
  mkdir -p "$T/root/bin" "$T/root/tools"
  cp -r "$CEL_ROOT/tools/dash" "$CEL_ROOT/tools/bots" "$CEL_ROOT/tools/drive" "$T/root/tools/"
  cp "$CEL_ROOT/tools/http-security.mjs" "$CEL_ROOT/tools/under-suite.mjs" "$T/root/tools/"
  # the suite seam (port 0) is honoured under this checkout's own tests/run.sh
  ln -s "$CEL_ROOT/tests" "$T/root/tests"
  cp "$T/bin/cel" "$T/root/bin/cel"
  CEL_ROOT="$T/root" CEL_INBOX_DIR="$T/inbox" _dash_launch "$T/dash.log" \
    "{\"name\":\"$me\",\"wsdir\":\"$T/$me\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" \
    "$T/bin:$PATH" "$T/root/tools/dash/server.mjs" || return 1
  # the first read starts the box rows' fetch; the one after it carries them
  curl -sf -m 10 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/state" || true
  STATE="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/state")"
}

# The box rows are in the Box panel, never in the workspace's own services
# list - tagged "box", or "host" as they were for one day - and the
# subscriptions come with them.
test_dash_box_panel_is_drawn_once_apart_from_workspace_services() {
  _dash_box_boot alpha
  assert_eq "$(printf '%s' "$STATE" | jq -r '[.boxServices[].name] | join(",")')" "cel-auth-broker,cel-gateway"
  assert_eq "$(printf '%s' "$STATE" | jq -r '[.services[].name] | join(",")')" "builder"
  _dash_shutdown
}



# THE SUBSCRIPTIONS CARD IS `cel quota --json`: the same rows `cel quota`
# prints - one per account, every window.
test_dash_box_card_carries_every_account_from_cel_quota() {
  _dash_box_boot alpha
  assert_eq "$(printf '%s' "$STATE" | jq -r '[.subscriptions[].account] | join(",")')" "acct-A,acct-B"
  assert_eq "$(printf '%s' "$STATE" | jq -r '[.subscriptions[0].windows[] | .name + (if .scope then " " + .scope else "" end)] | join(",")')" "5h,7d Fable"
  _dash_shutdown
}


# The gateway panel is a loopback page. Viewed on loopback the card links it;
# viewed from anywhere else it shows the tunnel instead, never a link that
# would 404 off the box - or tempt someone to expose it.
test_dash_gateway_panel_link_only_on_loopback() {
  _dash_box_boot alpha
  assert_eq "$(printf '%s' "$STATE" | jq -r '.gatewayPanel.url')" "http://127.0.0.1:47411/management.html"
  assert_eq "$(printf '%s' "$STATE" | jq -r '.gatewayPanel.loopback')" true
  assert_contains "$(printf '%s' "$STATE" | jq -r '.gatewayPanel.ssh')" "ssh -L 47411:127.0.0.1:47411"
  local off; off="$(curl -sf -H 'X-Forwarded-For: 100.64.0.9' "http://127.0.0.1:$DASH_PORT/api/state" | jq -r '.gatewayPanel.loopback')"
  assert_eq "$off" true
  _dash_shutdown
}
