# shellcheck shell=bash
# THE DOOR, END TO END (b89 a5b): the fence a launched agent meets. A real
# `cel gateway-door` process - the suite's runtime built from this checkout's
# HEAD (CEL_SUITE_RT_BIN), or CEL_TEST_DOOR_BIN - runs in front of a fake gateway (python3, which
# records every request it is sent). The door token, the policy and the pool map
# are the ones lib/gateway.sh writes. Both directions are refused before the
# gateway sees the request, and neither the door token nor the gateway's key
# reaches a log the test can read.
#
# Nothing here is the box's: the state dir, config and services are fixtures
# under mktemp, the gateway is the fake, and the door binary is only ever run
# with --probe and the --state, --port and --gateway of this test.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"
source "$CEL_ROOT/lib/gateway.sh"

DOOR_GW_KEY='not-a-real-gateway-key'

_door_bin() { # the runtime that has the door: the suite's seam, or the box's runtime for this checkout
  printf '%s' "${CEL_TEST_DOOR_BIN:-${CEL_SUITE_RT_BIN:?door test needs the suite runtime - run it via tests/run.sh}}"
}
_door_free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

# The fake gateway: answers POST with 200 and records the request's path, the
# bearer it was sent, and its body; GET /healthz and /v1/models answer as the
# gateway does.
_door_fake_gateway_py() { # <file>
  cat >"$1" <<'PY'
import http.server, json, sys
LOG, PORTFILE = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def _send(self, code, body):
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        self._send(200, b'{"data":[]}' if self.path.startswith("/v1/models") else b"ok")
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", "0")))
        with open(LOG, "a") as f:
            f.write(json.dumps({"path": self.path, "auth": self.headers.get("authorization", ""),
                                "body": body.decode()}) + "\n")
        self._send(200, b'{"ok":true}')
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(PORTFILE, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
}

_door_setup() {
  T="$(mktemp -d)"
  # every exit path, a failed assertion or the runner's set -e included, stops the door and the fake gateway
  trap _door_teardown EXIT
  trap 'exit 143' INT TERM
  export CEL_CONFIG_FILE="$T/config.yaml" CEL_GATEWAY_STATE="$T/state" \
    CEL_SERVICES_D="$T/services.d" CEL_SERVICES_STATE="$T/services-state" CEL_REGISTRY="$T/registry.yaml"
  mkdir -p "$CEL_GATEWAY_STATE/auth" "$CEL_SERVICES_D"
  chmod 700 "$CEL_GATEWAY_STATE" "$CEL_GATEWAY_STATE/auth"
  printf '%s\n' "$DOOR_GW_KEY" >"$CEL_GATEWAY_STATE/api-key"
  chmod 600 "$CEL_GATEWAY_STATE/api-key"
  printf '{"type":"claude","account_uuid":"uuid-acme"}' >"$CEL_GATEWAY_STATE/auth/claude-11111111-acme@example.invalid.json"
  printf '{"type":"claude","account_uuid":"uuid-blue"}' >"$CEL_GATEWAY_STATE/auth/claude-22222222-blue@example.invalid.json"
  chmod 600 "$CEL_GATEWAY_STATE"/auth/*.json
  local work personal
  work="$(printf uuid-acme | sha256sum | cut -c1-6)"
  personal="$(printf uuid-blue | sha256sum | cut -c1-6)"
  cat >"$CEL_CONFIG_FILE" <<EOF
gateway:
  port: 8317
  pools:
    work: { accounts: ["$work"] }
    personal: { accounts: ["$personal"] }
  default_pool: work
  workspace_pools:
    acme: work
    blue: personal
EOF
  # applied: what `cel gateway pools --apply` leaves behind for the door
  printf '{}' >"$CEL_GATEWAY_STATE/pools-applied.json"
  gateway_door_token_ensure acme && gateway_door_token_ensure blue || return 1
}

# Starts the fake gateway and the door; refuses (rc 1) when the door binary is
# not one that has the door.
_door_start() {
  local bin out
  bin="$(_door_bin)"
  out="$("$bin" gateway-door --probe 2>&1)" || true
  grep -qx 'usage: cel gateway-door' <<<"$out" \
    || { echo "the runtime at $bin has no gateway door (got: $out) - run cel update, or set CEL_TEST_DOOR_BIN"; return 1; }
  _door_fake_gateway_py "$T/fake-gw.py"
  python3 "$T/fake-gw.py" "$T/gw.log" "$T/gw.port" >/dev/null 2>&1 &
  GW_PID=$!
  local i=0
  while [ ! -s "$T/gw.port" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  GW_PORT="$(cat "$T/gw.port")"
  DOOR_PORT="$(_door_free_port)"
  "$bin" gateway-door --state "$CEL_GATEWAY_STATE" --port "$DOOR_PORT" \
    --gateway "http://127.0.0.1:$GW_PORT" >"$T/door.log" 2>&1 &
  DOOR_PID=$!
  i=0
  until curl -s --noproxy '*' -m 2 -o /dev/null "http://127.0.0.1:$DOOR_PORT/healthz"; do
    sleep 0.05; i=$((i + 1))
    [ "$i" -lt 100 ] || { echo "the door did not answer on $DOOR_PORT: $(cat "$T/door.log")"; return 1; }
  done
}
_door_stop() {
  # a killed child's wait is 143, and the runner's set -e would end the test there with no message
  if [ -n "${DOOR_PID:-}" ]; then kill "$DOOR_PID" 2>/dev/null || true; wait "$DOOR_PID" 2>/dev/null || true; fi
  if [ -n "${GW_PID:-}" ]; then kill "$GW_PID" 2>/dev/null || true; wait "$GW_PID" 2>/dev/null || true; fi
  DOOR_PID="" GW_PID=""
}
_door_teardown() {
  _door_stop
  # idempotent: the EXIT trap set by _door_setup runs this again after a test has already called it
  [ -z "${T:-}" ] || rm -rf "$T"
  T=""
  unset CEL_CONFIG_FILE CEL_GATEWAY_STATE CEL_SERVICES_D CEL_SERVICES_STATE CEL_REGISTRY
}

# One model request as a client sends it: "<status> <body>".
_door_post() { # <bearer> <body json>
  local code
  code="$(curl -s --noproxy '*' -m 10 -o "$T/resp" -w '%{http_code}' \
    -H "authorization: Bearer $1" -H 'content-type: application/json' \
    -d "$2" "http://127.0.0.1:$DOOR_PORT/v1/messages")" || true
  printf '%s %s' "$code" "$(cat "$T/resp")"
}

# a5b, both directions: the work workspace's token asking personal is refused,
# and the personal workspace's token asking work is refused, each naming both
# pools; nothing refused reaches the gateway; the permitted request does, with
# the gateway's key and not the door token. A bare claude id is refused, and
# the gateway's own key is not a door token.
test_a_work_token_asking_personal_and_a_personal_token_asking_work_are_both_refused() {
  _door_setup || { echo "setup failed"; _door_teardown; return 1; }
  _door_start || { _door_teardown; return 1; }
  local acme blue r
  acme="$(cat "$(gateway_door_token_file acme)")"
  blue="$(cat "$(gateway_door_token_file blue)")"

  r="$(_door_post "$acme" '{"model":"personal/claude-opus-5-5","max_tokens":5}')"
  assert_contains "$r" "403 " || { _door_teardown; return 1; }
  assert_contains "$r" "acme's agents bill pool work; this request names personal/claude-opus-5-5" || { _door_teardown; return 1; }

  r="$(_door_post "$blue" '{"model":"work/claude-opus-5-5","max_tokens":5}')"
  assert_contains "$r" "403 " || { _door_teardown; return 1; }
  assert_contains "$r" "blue's agents bill pool personal; this request names work/claude-opus-5-5" || { _door_teardown; return 1; }

  [ ! -s "$T/gw.log" ] || { echo "a refused request reached the gateway: $(cat "$T/gw.log")"; _door_teardown; return 1; }

  r="$(_door_post "$acme" '{"model":"work/claude-opus-5-5","max_tokens":5}')"
  assert_contains "$r" "200 " || { _door_teardown; return 1; }
  r="$(_door_post "$blue" '{"model":"personal/claude-opus-5-5","max_tokens":5}')"
  assert_contains "$r" "200 " || { _door_teardown; return 1; }
  assert_eq "$(wc -l <"$T/gw.log")" 2 || { _door_teardown; return 1; }
  assert_eq "$(jq -r .auth "$T/gw.log" | sort -u)" "Bearer $DOOR_GW_KEY" \
    || { echo "the gateway was not sent the gateway key"; _door_teardown; return 1; }

  r="$(_door_post "$acme" '{"model":"claude-opus-5-5","max_tokens":5}')"
  assert_contains "$r" "400 " || { _door_teardown; return 1; }
  assert_contains "$r" "claude-opus-5-5 names no pool" || { _door_teardown; return 1; }
  r="$(_door_post "$DOOR_GW_KEY" '{"model":"work/claude-opus-5-5"}')"
  assert_contains "$r" "401 " || { _door_teardown; return 1; }
  assert_eq "$(wc -l <"$T/gw.log")" 2 || { _door_teardown; return 1; }

  # the door token is never in what the gateway saw, nor in the door's log
  ! grep -qF "$acme" "$T/gw.log" "$T/door.log" || { echo "a door token reached a log"; _door_teardown; return 1; }
  ! grep -qF "$blue" "$T/gw.log" "$T/door.log" || { echo "a door token reached a log"; _door_teardown; return 1; }
  _door_teardown
}

# The door reads the gateway's key at each request, so a rotation of that key
# needs no door restart: the next request is sent with the new key.
test_the_door_reads_the_gateway_key_at_each_request_so_a_rotation_needs_no_restart() {
  _door_setup || { _door_teardown; return 1; }
  _door_start || { _door_teardown; return 1; }
  local acme r
  acme="$(cat "$(gateway_door_token_file acme)")"
  r="$(_door_post "$acme" '{"model":"work/claude-opus-5-5"}')"
  assert_contains "$r" "200 " || { _door_teardown; return 1; }
  printf 'gw-key-rotated-0123456789abcdef\n' >"$CEL_GATEWAY_STATE/api-key"
  r="$(_door_post "$acme" '{"model":"work/claude-opus-5-5"}')"
  assert_contains "$r" "200 " || { _door_teardown; return 1; }
  assert_eq "$(jq -r .auth "$T/gw.log" | tail -n 1)" "Bearer gw-key-rotated-0123456789abcdef" \
    || { echo "the door kept the old key"; _door_teardown; return 1; }
  _door_teardown
}

# The policy and the token files are private, and the policy holds no token.
test_the_door_policy_and_tokens_are_private_and_the_policy_holds_no_token() {
  _door_setup || { _door_teardown; return 1; }
  assert_eq "$(stat -c %a "$(gateway_door_policy_file)")" 600 || { _door_teardown; return 1; }
  assert_eq "$(stat -c %a "$(gateway_door_token_file acme)")" 600 || { _door_teardown; return 1; }
  local acme; acme="$(cat "$(gateway_door_token_file acme)")"
  ! grep -qF "$acme" "$(gateway_door_policy_file)" || { echo "the policy holds the raw token"; _door_teardown; return 1; }
  _door_teardown
}
