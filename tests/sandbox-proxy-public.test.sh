# shellcheck shell=bash
# THE MODEL PROXY ON THE PUBLIC PATH (docs/sandboxes.md "Model access on
# Daytona"): the box's Tailscale funnel publishes `<prefix>` (default
# /cel-proxy) to the proxy, so a remote sandbox reaches it from the internet.
# Here the funnel is played by curl on loopback with the prefix (and the
# X-Forwarded-For header the funnel's local proxy sets), `tailscale` by a
# stand-in (CEL_TAILSCALE), and the gateway by a small Python server.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# Unauthenticated requests one source may make in a minute (cel-proxy
# SOURCE_FAILS_PER_MIN).
_PP_PER_SOURCE=60

_pp() { # -> T, SB; a fresh fake provider, runtime and box config
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  SB="$XDG_DATA_HOME/cel/sandbox"
  export CEL_SANDBOX_FAKE_DIR="$T/fake" DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox" \
    CEL_CONFIG_FILE="$T/config.yaml"
  unset CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW CEL_TAILSCALE CEL_SANDBOX_PROXY_ADDR
}
_cel() { "$CEL_ROOT/bin/cel" "$@"; }
_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

# A gateway stand-in: answers every POST with usage figures and records the
# path it was asked for in $T/seen.paths. -> GPORT
_gateway() {
  python3 - "$T/gport" "$T/seen.paths" <<'PY' &
import http.server, json, sys
port_file, seen = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", 0)))
        with open(seen, "a") as f:
            f.write(self.path + "\n")
        body = json.dumps({"ok": True, "usage": {"prompt_tokens": 3, "completion_tokens": 4, "total_tokens": 7}}).encode()
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(s.server_address[1]))
s.serve_forever()
PY
  local i; for i in $(seq 1 100); do [ -s "$T/gport" ] && break; sleep 0.1; done
  GPORT="$(cat "$T/gport" 2>/dev/null)"
  [ -n "$GPORT" ] || { echo "gateway stand-in did not start"; return 1; }
}

_proxy() { # [VAR=value...] -> PPORT, PROXY; a proxy on a free port, listening
  PPORT="$(_port)"
  env "$@" CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$GPORT" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$PPORT" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  PROXY=$!
  local i; for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && return 0; sleep 0.1; done
  echo "the proxy did not start: $(cat "$T/proxy.log")"; return 1
}

_post() { # <path> [curl args...] -> the status code; the body in $T/body
  local p="$1"; shift
  curl -s -o "$T/body" -w '%{http_code}' -H 'content-type: application/json' \
    -d '{"model":"m1","max_tokens":5}' "$@" "http://127.0.0.1:$PPORT$p"
}

_token() { # [create flags...] -> "<token> <id>"
  _cel sandbox create --provider fake --owner alice --models m1 --max-requests 50 --max-tokens 100000 "$@" \
    | jq -r '"\(.token) \(.id)"'
}

test_sandbox_proxy_public_prefix_is_stripped_before_the_allowlist_and_lookalikes_are_refused() {
  _pp || return 1
  _gateway || return 1
  # A prefix of the owner's choosing, written with a trailing slash.
  printf 'sandbox:\n  proxy_public_prefix: /edge/models/\n' >"$CEL_CONFIG_FILE"
  _proxy || return 1
  local tok code p
  read -r tok _ <<<"$(_token)"
  code="$(_post /edge/models/v1/messages -H "Authorization: Bearer $tok")"
  assert_eq "$code" 200 || { cat "$T/body"; return 1; }
  # Local callers keep the plain path.
  code="$(_post /v1/chat/completions -H "Authorization: Bearer $tok")"
  assert_eq "$code" 200 || return 1
  for p in /edge/modelsX/v1/messages /edge/models /edge/models/ /edge/models//v1/messages \
    /edge/models/edge/models/v1/messages /x/edge/models/v1/messages /edge/models/v1/models; do
    code="$(_post "$p" -H "Authorization: Bearer $tok")"
    assert_eq "$code" 404 || { echo "path $p was not refused"; return 1; }
  done
  # The gateway saw the model paths only, the prefix taken off.
  assert_eq "$(tr '\n' ' ' <"$T/seen.paths")" "/v1/messages /v1/chat/completions " || return 1
  kill "$PROXY"; rm -rf "$T"
}

test_sandbox_proxy_public_refuses_to_start_on_an_invalid_prefix() {
  _pp || return 1
  local rc=0 out
  printf 'sandbox:\n  proxy_public_prefix: "cel proxy"\n' >"$CEL_CONFIG_FILE"
  out="$(CEL_GATEWAY_KEY=k CEL_SANDBOX_PROXY_ADDR=127.0.0.1:0 timeout 10 "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>&1)" || rc=$?
  assert_eq "$rc" 2 || { echo "$out"; return 1; }
  assert_contains "$out" "proxy_public_prefix" || return 1
  case "$out" in *listening*) echo "it listened anyway"; return 1 ;; esac
  rm -rf "$T"
}

test_sandbox_proxy_public_refuses_every_unauthenticated_caller_alike_then_rate_limits_its_source() {
  _pp || return 1
  _gateway || return 1
  local tok id old oldid dead deadid code i b
  read -r old oldid <<<"$(_token --token-ttl 1)"
  read -r dead deadid <<<"$(_token)"
  _cel sandbox destroy "$deadid" >/dev/null || return 1
  read -r tok id <<<"$(_token)"
  # Two minutes on: the one-minute token has expired, the others not.
  _proxy CEL_SANDBOX_NOW="$(($(date +%s) + 120))" || return 1
  code="$(_post /cel-proxy/v1/messages)"; assert_eq "$code" 401 || return 1
  cp "$T/body" "$T/b.none"
  code="$(_post /cel-proxy/v1/messages -H 'Authorization: Bearer celsbx_nope')"; assert_eq "$code" 401 || return 1
  cp "$T/body" "$T/b.unknown"
  code="$(_post /cel-proxy/v1/messages -H "Authorization: Bearer $old")"; assert_eq "$code" 401 || return 1
  cp "$T/body" "$T/b.expired"
  code="$(_post /cel-proxy/v1/messages -H "Authorization: Bearer $dead")"; assert_eq "$code" 401 || return 1
  cp "$T/body" "$T/b.destroyed"
  # One body for all four: no word of which check failed, no id, no path.
  for b in unknown expired destroyed; do
    cmp -s "$T/b.none" "$T/b.$b" || { echo "the $b refusal differs: $(cat "$T/b.$b") vs $(cat "$T/b.none")"; return 1; }
  done
  assert_eq "$(jq -r .error.message "$T/b.none")" "unauthorized" || return 1
  if grep -qiE "$oldid|$deadid|expired|unknown|destroy|token|/" "$T/b.none"; then
    echo "the 401 says too much: $(cat "$T/b.none")"; return 1
  fi
  code="$(_post /cel-proxy/v1/messages -H "Authorization: Bearer $tok")"; assert_eq "$code" 200 || return 1
  # Four failures so far; the source may fail up to its budget, then is
  # refused before any token is looked at - a good one included.
  for i in $(seq 5 "$_PP_PER_SOURCE"); do
    code="$(_post /v1/messages -H "Authorization: Bearer celsbx_nope$i")"
    [ "$code" = 401 ] || { echo "unauthenticated request $i got $code"; return 1; }
  done
  code="$(_post /v1/messages -H 'Authorization: Bearer celsbx_again')"; assert_eq "$code" 429 || return 1
  code="$(_post /v1/messages -H "Authorization: Bearer $tok")"; assert_eq "$code" 429 || return 1
  if grep -qE "$id|127\.0\.0\.1|/" "$T/body"; then echo "the 429 says too much: $(cat "$T/body")"; return 1; fi
  assert_eq "$(tr '\n' ' ' <"$T/seen.paths")" "/v1/messages " || return 1
  jq -e 'select(.reason == "unknown token" and .source == "127.0.0.1")' "$SB/audit.jsonl" >/dev/null \
    || { echo "no audit row naming the source"; return 1; }
  kill "$PROXY"; rm -rf "$T"
}

test_sandbox_proxy_public_trusts_forwarded_for_only_on_the_public_prefix() {
  _pp || return 1
  _gateway || return 1
  _proxy || return 1
  local tok code i
  read -r tok _ <<<"$(_token)"
  # By the public prefix the funnel's X-Forwarded-For names the source: one
  # client spends its own budget, not another's.
  for i in $(seq 1 "$_PP_PER_SOURCE"); do
    code="$(_post /cel-proxy/v1/messages -H 'Authorization: Bearer celsbx_nope' -H 'X-Forwarded-For: 203.0.113.7')"
    [ "$code" = 401 ] || { echo "public request $i got $code"; return 1; }
  done
  code="$(_post /cel-proxy/v1/messages -H 'Authorization: Bearer celsbx_nope' -H 'X-Forwarded-For: 203.0.113.7')"
  assert_eq "$code" 429 || return 1
  code="$(_post /cel-proxy/v1/messages -H "Authorization: Bearer $tok" -H 'X-Forwarded-For: 203.0.113.7')"
  assert_eq "$code" 429 || return 1
  code="$(_post /cel-proxy/v1/messages -H 'Authorization: Bearer celsbx_nope' -H 'X-Forwarded-For: 203.0.113.8')"
  assert_eq "$code" 401 || { echo "another client was refused for the first one's failures"; return 1; }
  # Off the public prefix a forged X-Forwarded-For is ignored: every request
  # is the TCP peer's, however the header changes.
  for i in $(seq 1 "$_PP_PER_SOURCE"); do
    code="$(_post /v1/messages -H 'Authorization: Bearer celsbx_nope' -H "X-Forwarded-For: 198.51.100.$i")"
    [ "$code" = 401 ] || { echo "local request $i got $code"; return 1; }
  done
  code="$(_post /v1/messages -H 'Authorization: Bearer celsbx_nope' -H 'X-Forwarded-For: 198.51.100.200')"
  assert_eq "$code" 429 || { echo "a forged X-Forwarded-For bought a fresh budget"; return 1; }
  # The public prefix with no X-Forwarded-For is the peer's too.
  code="$(_post /cel-proxy/v1/messages -H 'Authorization: Bearer celsbx_nope')"
  assert_eq "$code" 429 || return 1
  jq -e 'select(.source == "203.0.113.7")' "$SB/audit.jsonl" >/dev/null || { echo "no audit row for the forwarded client"; return 1; }
  if jq -e 'select((.source // "") | startswith("198.51.100."))' "$SB/audit.jsonl" >/dev/null; then
    echo "a forged address reached the audit"; return 1
  fi
  [ ! -s "$T/seen.paths" ] || { echo "an unauthenticated request reached the gateway"; return 1; }
  kill "$PROXY"; rm -rf "$T"
}

# A stand-in `tailscale`: `funnel status --json` and `status --json` answer
# from $T/funnel.json and $T/status.json; anything else is recorded in
# $T/ts-changed and fails, so a run that would change the box is seen.
_tailscale() {
  cat >"$T/tailscale" <<SH
#!/bin/sh
case "\$*" in
  "funnel status --json") cat "$T/funnel.json" ;;
  "status --json") cat "$T/status.json" ;;
  *) echo "\$*" >>"$T/ts-changed"; exit 1 ;;
esac
SH
  chmod +x "$T/tailscale"
  export CEL_TAILSCALE="$T/tailscale"
  printf '{"Self":{"DNSName":"box.example.ts.net.","HostName":"box"}}\n' >"$T/status.json"
  printf '{}\n' >"$T/funnel.json"
}

_funnel() { # <mount> <proxy target> [allow funnel: true|false]
  jq -n --arg m "$1" --arg t "$2" --argjson f "${3:-true}" \
    '{TCP: {"443": {HTTPS: true}},
      Web: {"box.example.ts.net:443": {Handlers: {"/": {Proxy: "http://127.0.0.1:7781"}, ($m): {Proxy: $t}}}},
      AllowFunnel: {"box.example.ts.net:443": $f}}' >"$T/funnel.json"
}

test_sandbox_proxy_public_expose_print_gives_the_commands_and_changes_nothing() {
  _pp || return 1
  _tailscale
  local out
  # The host from tailscale's own status.
  out="$(_cel sandbox expose print)" || { echo "print failed: $out"; return 1; }
  assert_eq "$(jq -r '.publish[0]' <<<"$out")" \
    "tailscale funnel --bg --https=443 --set-path=/cel-proxy http://127.0.0.1:8318/cel-proxy" || return 1
  assert_eq "$(jq -r '.config | join("\n")' <<<"$out")" \
    "$(printf 'sandbox:\n  proxy_public_url: https://box.example.ts.net/cel-proxy')" || return 1
  assert_eq "$(jq -r '.undo[0]' <<<"$out")" "tailscale funnel --https=443 --set-path=/cel-proxy off" || return 1
  assert_eq "$(jq -r .host_from <<<"$out")" tailscale || return 1
  # The proxy's address and the prefix follow their settings; the host follows the config.
  printf 'sandbox:\n  proxy_public_prefix: /models\n  proxy_public_url: https://other.example.ts.net/models\n' >"$CEL_CONFIG_FILE"
  out="$(CEL_SANDBOX_PROXY_ADDR=127.0.0.1:9911 _cel sandbox expose print)" || return 1
  assert_eq "$(jq -r '.publish[0]' <<<"$out")" \
    "tailscale funnel --bg --https=443 --set-path=/models http://127.0.0.1:9911/models" || return 1
  assert_contains "$(jq -r '.config[1]' <<<"$out")" "https://other.example.ts.net/models" || return 1
  # No tailscale and no URL: a placeholder host, still an answer.
  : >"$CEL_CONFIG_FILE"
  out="$(CEL_TAILSCALE="$T/no-such-tailscale" _cel sandbox expose print)" || { echo "print without tailscale failed"; return 1; }
  assert_eq "$(jq -r .host_from <<<"$out")" placeholder || return 1
  assert_contains "$(jq -r '.config[1]' <<<"$out")" "proxy_public_url: https://" || return 1
  [ ! -e "$T/ts-changed" ] || { echo "print ran: $(cat "$T/ts-changed")"; return 1; }
  rm -rf "$T"
}

test_sandbox_proxy_public_expose_status_checks_the_funnel_and_probes_for_a_401() {
  _pp || return 1
  _gateway || return 1
  _proxy || return 1
  _tailscale
  local out rc
  export CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$PPORT"
  printf 'sandbox:\n  proxy_public_url: http://127.0.0.1:%s/cel-proxy\n' "$PPORT" >"$CEL_CONFIG_FILE"
  _funnel /cel-proxy "http://127.0.0.1:$PPORT/cel-proxy"
  rc=0; out="$(_cel sandbox expose status)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; return 1; }
  assert_eq "$(jq -r '"\(.published) \(.funnel) \(.probe)"' <<<"$out")" "true box.example.ts.net:443 401" || return 1
  # Not published.
  printf '{}\n' >"$T/funnel.json"
  rc=0; out="$(_cel sandbox expose status)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$(jq -r .published <<<"$out")" false || return 1
  assert_contains "$(jq -r .reason <<<"$out")" "not published" || return 1
  # Published to the proxy's root: the funnel would strip the prefix.
  _funnel /cel-proxy "http://127.0.0.1:$PPORT"
  rc=0; out="$(_cel sandbox expose status)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(jq -r .reason <<<"$out")" "http://127.0.0.1:$PPORT/cel-proxy" || return 1
  # Served on the tailnet only.
  _funnel /cel-proxy "http://127.0.0.1:$PPORT/cel-proxy" false
  rc=0; out="$(_cel sandbox expose status)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(jq -r .reason <<<"$out")" "funnel" || return 1
  # No tailscale: a clear answer, not a crash.
  rc=0; out="$(CEL_TAILSCALE="$T/no-such-tailscale" _cel sandbox expose status)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(jq -r .reason <<<"$out")" "tailscale" || return 1
  # Published, but the URL answers something other than the proxy's 401.
  _funnel /cel-proxy "http://127.0.0.1:$PPORT/cel-proxy"
  printf 'sandbox:\n  proxy_public_url: http://127.0.0.1:%s/cel-proxy\n' "$GPORT" >"$CEL_CONFIG_FILE"
  rc=0; out="$(_cel sandbox expose status)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$(jq -r .probe <<<"$out")" 200 || return 1
  # No URL set: nothing to probe, and it says what to set.
  : >"$CEL_CONFIG_FILE"
  rc=0; out="$(_cel sandbox expose status)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(jq -r .reason <<<"$out")" "proxy_public_url" || return 1
  [ ! -e "$T/ts-changed" ] || { echo "status ran: $(cat "$T/ts-changed")"; return 1; }
  kill "$PROXY"; rm -rf "$T"
}
