# shellcheck shell=bash
# THE SUBSCRIPTION FIXTURE AND ITS PROVIDER STUB, shared by the quota suite and the
# steward suite. Everything here runs against a stub HTTP server under a temporary
# HOME: a test that reaches a real provider spends the owner's windows.
# A test sources it after lib/common.sh, and calls _quota_setup then
# _quota_stub_server, which points CEL_SUB_ANTHROPIC_URL and CEL_SUB_CODEX_URL at it.
# A miniature signed-in box. Fixture tokens are obviously fake and obviously
# distinct, because the strongest assertion in this file is that NO output
# ever contains one of them.
# Deliberately NOT shaped like the real credentials: the hygiene sweep reads
# this tree for anything that looks like a provider token, and a fixture that
# trips it teaches everyone to ignore the sweep.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
PI_TOKEN='fixture-claude-pi-value'
CC_TOKEN='fixture-claude-code-value'
CX_TOKEN='fixture-codex-value'
CX_ACCOUNT='acct-alpha-1'

_quota_setup() { # [--same-claude-token]
  T="$(mktemp -d)"
  export HOME="$T/home"
  mkdir -p "$HOME/.pi/agent" "$HOME/.claude" "$HOME/.codex"
  export CEL_CACHE="$T/cache"
  local cc="$CC_TOKEN"
  [ "${1:-}" = --same-claude-token ] && cc="$PI_TOKEN"

  jq -nc --arg t "$PI_TOKEN" '{anthropic: {access: $t, refresh: "r"}}' \
    > "$HOME/.pi/agent/auth.json"
  jq -nc --arg t "$cc" '{claudeAiOauth: {accessToken: $t, scopes: ["user:inference"]}}' \
    > "$HOME/.claude/.credentials.json"
  jq -nc --arg t "$CX_TOKEN" --arg a "$CX_ACCOUNT" \
    '{auth_mode: "chatgpt", tokens: {access_token: $t, account_id: $a}}' \
    > "$HOME/.codex/auth.json"
}

_quota_teardown() { rm -rf "$T"; }

# One stub for both providers. It answers by PATH, counts the hits per path so
# the cache can be proved, and records the headers so the Claude beta header
# and the Codex account header are asserted rather than assumed.
#
# A THIRD BODY, PICKED BY BEARER. Account identity turns on whether two Claude logins
# read the same windows or different ones, and the only thing that tells the
# two reads apart is the token they present - so the stub answers the
# claude-code token from its own file when one is given.
_quota_stub_server() { # <claude-json> <codex-json> [claude-code-json]
  printf '%s' "$1" > "$T/claude.json"
  printf '%s' "$2" > "$T/codex.json"
  printf '%s' "${3:-$1}" > "$T/claude-cc.json"
  export STUB_CC_TOKEN="$CC_TOKEN"
  cat >"$T/stub.mjs" <<'EOF'
import { createServer } from 'node:http';
import { appendFileSync, existsSync, readFileSync, writeFileSync } from 'node:fs';
const dir = process.env.STUB_DIR;
// A DEAD MAN'S SWITCH, BECAUSE A TRAP IS NOT ENOUGH. On 2026-09-23 a stub
// outlived the test that started it and the suite sat on the box-wide lock for
// 54 minutes with another worker retrying flock behind it. A test that fails
// its assertion never reaches its cleanup line, and a runner killed with -9
// never runs its EXIT trap either - so the server also ends itself, and no
// leak can outlive one test by more than a minute.
setTimeout(() => process.exit(0), 60000);
const s = createServer((req, res) => {
  // A PROBE OF / IS NOT A CALL. Something on the box probes new loopback ports
  // with `GET /`; counted, it would read as a provider call that never was.
  if (req.url === '/') { res.writeHead(404); res.end(); return; }
  appendFileSync(`${dir}/hits`, `${req.url}\n`);
  appendFileSync(`${dir}/headers`, `${JSON.stringify(req.headers)}\n`);
  const auth = String(req.headers.authorization || '');
  const file = req.url.includes('codex') ? 'codex.json'
    : auth.includes(process.env.STUB_CC_TOKEN || '\u0000') ? 'claude-cc.json'
    : 'claude.json';
  // A SLOW OR FAILING PROVIDER, SET PER TEST: a `delay` file holds the
  // milliseconds to wait before answering, a `fail` file the status to answer
  // with. One stub then serves a good read and a bad one within one test.
  const answer = () => {
    if (existsSync(`${dir}/fail`)) {
      res.writeHead(Number(readFileSync(`${dir}/fail`, 'utf8')) || 503, { 'content-type': 'text/plain' });
      res.end('provider unavailable');
      return;
    }
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(readFileSync(`${dir}/${file}`, 'utf8'));
  };
  setTimeout(answer, existsSync(`${dir}/delay`) ? Number(readFileSync(`${dir}/delay`, 'utf8')) || 0 : 0);
});
s.listen(0, '127.0.0.1', () => { writeFileSync(`${dir}/port`, String(s.address().port)); });
EOF
  export STUB_DIR="$T"
  rm -f "$T/port" "$T/hits" "$T/headers"
  node "$T/stub.mjs" >"$T/stub.log" 2>&1 </dev/null & STUB_PID=$!
  # shellcheck disable=SC2064
  trap "kill $STUB_PID 2>/dev/null || true" EXIT INT TERM
  # TWENTY SECONDS, NOT ONE. This box runs the whole fleet: a verifier run at
  # load 26 took longer than five seconds just to get node to the point of
  # calling listen(), and the test failed with 'stub server never listened'
  # about a stub that was starting perfectly well. A fixed short wait measures
  # the box's load, not the code under test. The poll exits the moment the
  # port file appears, so a quiet box pays nothing for the longer ceiling.
  local i=0
  while [ ! -s "$T/port" ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$T/port" ] || {
    # Say WHY it never listened: a bare 'never listened' sent the last reader
    # looking at the wrong thing entirely.
    printf 'stub server never listened after 20s; its log:\n%s\n' "$(cat "$T/stub.log" 2>/dev/null)"
    return 1
  }
  local base="http://127.0.0.1:$(cat "$T/port")"
  export CEL_SUB_ANTHROPIC_URL="$base/api/oauth/usage"
  export CEL_SUB_CODEX_URL="$base/backend-api/codex-wham/usage"
}

_quota_stub_stop() {
  [ -n "${STUB_PID:-}" ] || return 0
  kill "$STUB_PID" 2>/dev/null || true
  wait "$STUB_PID" 2>/dev/null || true
  STUB_PID=""
  trap - EXIT INT TERM
}

# The Anthropic OAuth usage shape, as the endpoint answers it. Its resets -
# and every fixture reading's here - are far ahead: a reading whose reset has
# passed is a window that is over, and reads as reset with no number.
_claude_body() { # [five-hour-pct] [seven-day-pct]
  jq -nc --argjson a "${1:-16.0}" --argjson b "${2:-41.0}" \
    '{five_hour: {utilization: $a, resets_at: "2099-09-18T09:00:00Z"},
      seven_day: {utilization: $b, resets_at: "2099-09-19T19:00:00Z"},
      extra_usage: {disabled_reason: "out_of_credits"},
      limits: []}'
}

# The Codex shape: `rate_limits.primary/secondary`, each a RateLimitWindow of
# used_percent / window_minutes / resets_in_seconds.
_codex_body() { # [primary-pct] [secondary-pct]
  jq -nc --argjson a "${1:-9.0}" --argjson b "${2:-62.0}" \
    '{rate_limits: {primary: {used_percent: $a, window_minutes: 300, resets_in_seconds: 1800},
                    secondary: {used_percent: $b, window_minutes: 10080, resets_in_seconds: 200000},
                    plan_type: "pro"}}'
}
