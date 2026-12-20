# shellcheck shell=bash
# TALK'S TEST FIXTURE (docs/talk.md), shared by the tests that run the real
# dashboard server with Talk on: a workspace that builds products with leads,
# the real `cel backlog` and `cel inbox`, and a stand-in for the voice
# provider that records what it was asked (tests/lib/talk-voice-standin.mjs).
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/fake-units.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)

TK_KEY="AIzaTEST-key-never-shown-0123456789"

_tk_absent() { case "$1" in *"$2"*) printf 'found what must not be there: [%s]\n' "$2" >&2; return 1 ;; esac; }
_tk_fail() { printf '%s\n' "$1" >&2; return 1; }

# The voice provider's stand-in (tests/lib/talk-voice-standin.mjs): Google's
# POST /v1beta/auth_tokens and the Live websocket, under a path no one but
# this test's dashboard knows. Each mint request is one line in this test's
# google.log. google.mode "deny" answers 403 as Google does for a bad key;
# "slow" answers after half a second, so grants asked at once are all in
# flight together; "no-resume" closes every resumed voice session at once.
#
# THE STAND-IN ANSWERS ONLY ITS OWN DASHBOARD. It binds port 0 and names the
# port the kernel gave it, as every test server does (tests/lib/ports.sh), so
# no other test is handed that port. Its base URL still carries a random path:
# anything else is answered 404 and kept apart in stray.log, and only POSTs to
# the token endpoint under it are counted, so a request that is not this
# dashboard's mint can never read as a grant minted twice or Google asked
# with no key.
_tk_google() {
  local prefix; prefix="/stand-in-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  : > "$T/google.log"; : > "$T/stray.log"
  node "$CEL_ROOT/tests/lib/talk-voice-standin.mjs" "$T/google.log" "$T/stray.log" "$T/google.mode" "$prefix" >"$T/google.out" 2>&1 &
  TK_GOOGLE_PID=$!
  # no time cap: the suite's per-test timeout bounds a stand-in that never starts
  while kill -0 "$TK_GOOGLE_PID" 2>/dev/null && ! grep -q '^port ' "$T/google.out" 2>/dev/null; do sleep 0.1; done
  grep -q '^port ' "$T/google.out" || _tk_fail "the Google stand-in did not start: $(cat "$T/google.out")"
  TK_GOOGLE="http://127.0.0.1:$(sed -n 's/^port //p' "$T/google.out")$prefix"
}

# Workspace alpha builds two products with leads, widget and gadget, each
# with a backlog item and a page of its own. TK_NO_KEY=1 starts the server
# with no Google key; TK_CONFIG is the box config's talk: section; TK_TWIN=1
# gives the box a second workspace, beta, which builds a widget of its own.
# TK_MAIL=1 puts a wrapper in front of the server's `cel`: its next `inbox
# send` after $T/mail.mode is written ("hold": delivered; anything else: not)
# says it has started ($T/mail.flying) and waits for $T/mail.go, so a test
# can end a talk while a message is on its way.
# Nothing of the caller's reaches the server: no Google key, no CEL_TALK_*
# knob. Each test has its own stand-in, port, log and dashboard, and the
# EXIT trap stops both however the test ends.
_tk_boot() {
  [ -z "${T:-}" ] || _tk_down
  local v
  for v in $(compgen -e); do
    case "$v" in GEMINI_API_KEY|GOOGLE_API_KEY|GOOGLE_GENAI_API_KEY|DASHSCOPE_API_KEY|OPENAI_API_KEY|CEL_TALK_*) unset "$v" ;; esac
  done
  T="$(mktemp -d)"
  trap '_tk_down' EXIT
  W="$T/alpha"
  mkdir -p "$T/bin" "$T/inbox" "$T/home" "$T/state" "$W/.cel/products/widget/pages" "$W/.cel/products/gadget/pages"
  printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[],\"workspaces\":[],\"panes\":[]}}'" > "$T/bin/herdr"
  # cel decide takes an answer (by voice too) as the dashboard's only from the
  # cel-dash unit's own main process: systemd's word for it (fake-units.sh)
  fake_units_install "$T/bin" "$T/units"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$T/bin/gh"
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  cat >"$W/workspace.yaml" <<'EOS'
name: alpha
products:
  - name: widget
    repos: [widget]
    lead: true
  - name: gadget
    repos: [gadget]
    lead: true
  - name: plain
    repos: [plain]
repos:
  - name: widget
    url: git@github.com:example/widget.git
  - name: gadget
    url: git@github.com:example/gadget.git
  - name: plain
    url: git@github.com:example/plain.git
EOS
  printf 'workspaces:\n  alpha: {path: "%s"}\n' "$W" > "$T/registry.yaml"
  local cfg; cfg="$(jq -nc --arg w "$W" '{name: "alpha", wsdir: $w, host: "127.0.0.1", port: 0, repos: [], services: []}')"
  if [ "${TK_TWIN:-0}" = 1 ]; then
    mkdir -p "$T/beta"
    printf 'name: beta\nproducts:\n  - {name: widget, repos: [widget], lead: true}\n' > "$T/beta/workspace.yaml"
    printf '  beta: {path: "%s"}\n' "$T/beta" >> "$T/registry.yaml"
    cfg="$(jq -c --arg b "$T/beta" '. + {workspaces: [{name, wsdir, repos, services}, {name: "beta", wsdir: $b, repos: [], services: []}]}' <<<"$cfg")"
  fi
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
  ( cd "$W" && "$CEL_ROOT/bin/cel" backlog add --title "Widget sign-in" --why "widget users cannot sign in" --product widget >/dev/null \
    && "$CEL_ROOT/bin/cel" backlog add --title "Gadget secret plan" --why "gadget only" --product gadget >/dev/null ) || return 1
  printf '# Widget plan\nShip the sign-in first.\n' > "$W/.cel/products/widget/pages/plan.md"
  printf '# Gadget plan\nNot for widget.\n' > "$W/.cel/products/gadget/pages/gadget-plan.md"
  printf 'talk:\n%s' "${TK_CONFIG:-}" > "$T/config.yaml"
  : > "$T/google.mode"
  _tk_google
  if [ "${TK_NO_KEY:-0}" = 1 ]; then unset GEMINI_API_KEY; else export GEMINI_API_KEY="$TK_KEY"; fi
  export CEL_TALK_GEMINI_BASE="$TK_GOOGLE" CEL_CONFIG_FILE="$T/config.yaml" CEL_DASH_STATE_DIR="$T/state"
  # TK_QWEN_BASE=ws://host:port: a stand-in for Alibaba's realtime endpoint, and a key for it
  [ -z "${TK_QWEN_BASE:-}" ] || export CEL_TALK_QWEN_BASE="$TK_QWEN_BASE" DASHSCOPE_API_KEY="$TK_KEY"
  if [ "${TK_MAIL:-0}" = 1 ]; then
    cat >"$T/bin/talk-cel" <<EOS
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "inbox send" ] && [ -s "$T/mail.mode" ]; then
  mode="\$(cat "$T/mail.mode")"; : > "$T/mail.mode"; : > "$T/mail.flying"
  while [ ! -e "$T/mail.go" ]; do sleep 0.05; done
  [ "\$mode" = hold ] || exit 1
fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOS
    chmod +x "$T/bin/talk-cel"
    export CEL_DASH_CEL="$T/bin/talk-cel"
  fi
  [ -z "${TK_FOCUS_SHA256:-}" ] || export CEL_TALK_FOCUS_SHA256="$TK_FOCUS_SHA256"
  _dash_launch "$T/dash.log" "$cfg" "$T/bin:$PATH" || return 1
  unset GEMINI_API_KEY DASHSCOPE_API_KEY CEL_TALK_GEMINI_BASE CEL_TALK_QWEN_BASE CEL_DASH_CEL
  PATH="$T/bin:$PATH" fake_unit "$T/units" cel-dash.service "$DASH_PID"
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
_tk_down() {
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  # the stand-in dies by the kill, so its wait is non-zero: under the
  # runner's set -e that must not end the teardown half done
  if [ -n "${TK_GOOGLE_PID:-}" ]; then kill "$TK_GOOGLE_PID" 2>/dev/null || true; wait "$TK_GOOGLE_PID" 2>/dev/null || true; fi
  TK_GOOGLE_PID=""
  if [ -n "${T:-}" ]; then rm -rf "$T"; fi; T=""; trap - EXIT
}
# POST /api/talk/<name> with the page's control token, as the owner's browser
# sends it from the dashboard (TK_SCRIPT=1: as a script would, plain curl);
# the body to $T/out, the status on stdout
_tk_post() {
  local action="$1" payload="$2"; shift 2
  # The fixture dashboard opens alpha unless a test grants a talk elsewhere.
  case "$action" in
    resume|tool|alive|end) payload="$(jq -c --arg ws "${TK_WS:-alpha}" '{ws: $ws} + .' <<<"$payload")" || return 1 ;;
  esac
  _tk_raw_post "$action" "$payload" "$@"
}
_tk_raw_post() { # <name> <json> [extra curl args...]   (TK_OUT: the body's file instead)
  local n="$1" b="$2"; shift 2
  local browser=(-H 'sec-fetch-site: same-origin' -H 'sec-fetch-mode: cors' -A 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0 Safari/537.36')
  [ "${TK_SCRIPT:-0}" = 0 ] || browser=()
  curl -s -m 30 -o "${TK_OUT:-$T/out}" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" "${browser[@]}" "$@" \
    -d "$b" "http://127.0.0.1:$DASH_PORT/api/talk/$n"
}
# the grant the owner's page sends: its browser is not driven (webdriver
# false) and he clicked Start (user activation)
TK_OWNER='{"ws":"alpha","product":"widget","webdriver":false,"activated":true}'
_tk_grant() { _tk_post grant "$TK_OWNER" >/dev/null; jq -r .session "$T/out"; }
_tk_tool() { # <session> <name> <args-json> -> the one response
  _tk_post tool "{\"session\":\"$1\",\"calls\":[{\"id\":\"c1\",\"name\":\"$2\",\"args\":$3}]}" >/dev/null
  jq -c '.responses[0].response' "$T/out"
}
