# shellcheck shell=bash
# Talk (docs/talk.md): a voice talk with a product's lead from the dashboard.
# The real server, the real `cel backlog` and `cel inbox`, and a stand-in for
# Google's token endpoint that records what it was asked.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/fake-units.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)
# `cel talk reply` as an agent, in this shell: the verb checks the caller
# against its launch, so each call is given one that says the same
source "$CEL_ROOT/lib/talk.sh"
source "$CEL_ROOT/tests/lib/launch-mirror.sh"
launch_mirror_wrap cmd_talk

TK_KEY="AIzaTEST-key-never-shown-0123456789"

_tk_absent() { case "$1" in *"$2"*) printf 'found what must not be there: [%s]\n' "$2" >&2; return 1 ;; esac; }
_tk_fail() { printf '%s\n' "$1" >&2; return 1; }

# Google's POST /v1beta/auth_tokens, under a path no one but this test's
# dashboard knows: each mint request is one line in this test's google.log.
# google.mode "deny" answers 403 as Google does for a bad key; "slow" answers
# after half a second, so grants asked at once are all in flight together.
#
# THE STAND-IN ANSWERS ONLY ITS OWN DASHBOARD. It binds port 0 and names the
# port the kernel gave it, as every test server does (tests/lib/ports.sh), so
# no other test is handed that port. Its base URL still carries a random path:
# anything else is answered 404 and kept apart in stray.log, and only POSTs to
# the token endpoint under it are counted, so a request that is not this
# dashboard's mint can never read as a grant minted twice or Google asked
# with no key.
_tk_google() {
  cat >"$T/google.mjs" <<'JS'
import { createServer } from 'node:http';
import { appendFileSync, readFileSync } from 'node:fs';
const [log, stray, modeFile, prefix] = process.argv.slice(2);
const srv = createServer(async (req, res) => {
  let body = '';
  for await (const c of req) body += c;
  const path = (req.url || '').startsWith(prefix) ? req.url.slice(prefix.length) : null;
  if (req.method !== 'POST' || path !== '/v1beta/auth_tokens') {
    appendFileSync(stray, JSON.stringify({ method: req.method, url: req.url }) + '\n');
    res.writeHead(404).end();
    return;
  }
  let parsed = null;
  try { parsed = JSON.parse(body || '{}'); } catch { parsed = body; }
  appendFileSync(log, JSON.stringify({ path, key: req.headers['x-goog-api-key'] || null, body: parsed }) + '\n');
  let mode = 'ok';
  try { mode = readFileSync(modeFile, 'utf8').trim(); } catch {}
  if (mode === 'deny') { res.writeHead(403, { 'content-type': 'application/json' }).end('{"error":{"code":403,"message":"Method doesn\'t allow unregistered callers (callers without established identity). Please use API Key."}}'); return; }
  if (mode === 'slow') await new Promise((r) => setTimeout(r, 500));
  res.writeHead(200, { 'content-type': 'application/json' }).end('{"name":"auth_tokens/stand-in-token"}');
});
srv.listen(0, '127.0.0.1', () => console.log(`port ${srv.address().port}`));
JS
  local prefix; prefix="/stand-in-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  : > "$T/google.log"; : > "$T/stray.log"
  node "$T/google.mjs" "$T/google.log" "$T/stray.log" "$T/google.mode" "$prefix" >"$T/google.out" 2>&1 &
  TK_GOOGLE_PID=$!
  # no time cap: the suite's per-test timeout bounds a stand-in that never starts
  while kill -0 "$TK_GOOGLE_PID" 2>/dev/null && ! grep -q '^port ' "$T/google.out" 2>/dev/null; do sleep 0.1; done
  grep -q '^port ' "$T/google.out" || _tk_fail "the Google stand-in did not start: $(cat "$T/google.out")"
  TK_GOOGLE="http://127.0.0.1:$(sed -n 's/^port //p' "$T/google.out")$prefix"
}

# Workspace alpha builds two products with leads, widget and gadget, each
# with a backlog item and a page of its own. TK_NO_KEY=1 starts the server
# with no Google key; TK_CONFIG is the box config's talk: section.
# Nothing of the caller's reaches the server: no Google key, no CEL_TALK_*
# knob. Each test has its own stand-in, port, log and dashboard, and the
# EXIT trap stops both however the test ends.
_tk_boot() {
  [ -z "${T:-}" ] || _tk_down
  local v
  for v in $(compgen -e); do
    case "$v" in GEMINI_API_KEY|GOOGLE_API_KEY|GOOGLE_GENAI_API_KEY|CEL_TALK_*) unset "$v" ;; esac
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
  _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$W\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  unset GEMINI_API_KEY CEL_TALK_GEMINI_BASE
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
_tk_post() { # <name> <json> [extra curl args...]   (TK_OUT: the body's file instead)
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

# Only the owner's own browser on the dashboard reaches the lead. A script,
# curl, a headless or driven browser, a page that was never clicked, a grant
# missing the page's hints, or a talk asked for as a test is a TEST talk: its
# transcript says so and stays in the dashboard's state, and no lead hears of it.
test_talk_a_scripted_or_test_session_reaches_no_lead() {
  _tk_boot
  local id kind body end='{"who":"owner","text":"Please add export to CSV."}'
  for kind in script flag headless webdriver unclicked no-hints no-webdriver-hint; do
    body="$TK_OWNER"
    case "$kind" in
      script) TK_SCRIPT=1 _tk_post grant "$body" >/dev/null ;;
      flag) _tk_post grant '{"ws":"alpha","product":"widget","webdriver":false,"activated":true,"test":true}' >/dev/null ;;
      headless) _tk_post grant "$body" -A 'Mozilla/5.0 (X11; Linux x86_64) HeadlessChrome/150.0' >/dev/null ;;
      webdriver) _tk_post grant '{"ws":"alpha","product":"widget","webdriver":true,"activated":true}' >/dev/null ;;
      unclicked) _tk_post grant '{"ws":"alpha","product":"widget","webdriver":false,"activated":false}' >/dev/null ;;
      no-hints) _tk_post grant '{"ws":"alpha","product":"widget"}' >/dev/null ;;
      no-webdriver-hint) _tk_post grant '{"ws":"alpha","product":"widget","activated":true}' >/dev/null ;;
    esac
    id="$(jq -r .session "$T/out")"
    [[ "$id" =~ ^[0-9a-f]{8}$ ]] || _tk_fail "$kind: no talk was granted: $(cat "$T/out")"
    assert_eq "$(jq -r .test "$T/out")" "true"
    _tk_tool "$id" draft_item '{"title":"Export to CSV","why":"sharing"}' >/dev/null
    assert_eq "$(_tk_post end "{\"session\":\"$id\",\"transcript\":[$end]}")" "200"
    assert_eq "$(jq -r .sent "$T/out")" "null"
    assert_eq "$(jq -r .test "$T/out")" "true"
    local file; file="$(jq -r .file "$T/out")"
    assert_contains "$file" "$T/state/talk/tests/"
    assert_contains "$(cat "$file")" "# TEST talk $id: widget"
    assert_contains "$(cat "$file")" "Test: Please add export to CSV."
    _tk_absent "$(cat "$file")" "Owner:"
  done
  [ ! -e "$W/.cel/products/widget/lead/talks" ] || _tk_fail "a test talk reached the lead's folder: $(ls "$W/.cel/products/widget/lead/talks")"
  assert_eq "$(jq -c 'select(.to == "widget-lead")' "$T/inbox/alpha.jsonl" 2>/dev/null)" ""
  # the owner's browser does reach it, labelled as the owner
  id="$(_tk_grant)"
  assert_eq "$(jq -r .test "$T/out")" "false"
  _tk_post end "{\"session\":\"$id\",\"transcript\":[$end]}" >/dev/null
  assert_contains "$(cat "$(jq -r .file "$T/out")")" "Owner: Please add export to CSV."
  assert_eq "$(jq -c 'select(.to == "widget-lead")' "$T/inbox/alpha.jsonl" | grep -c .)" "1"
  _tk_down
}
_tk_tool() { # <session> <name> <args-json> -> the one response
  _tk_post tool "{\"session\":\"$1\",\"calls\":[{\"id\":\"c1\",\"name\":\"$2\",\"args\":$3}]}" >/dev/null
  jq -c '.responses[0].response' "$T/out"
}

test_talk_grant_locks_the_session_and_never_hands_out_the_key() {
  _tk_boot
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"widget"}')" "200"
  local out; out="$(cat "$T/out")"
  assert_eq "$(jq -r .connect.token <<<"$out")" "auth_tokens/stand-in-token"
  assert_eq "$(jq -r .provider <<<"$out")" "gemini"
  assert_contains "$(jq -r .connect.url <<<"$out")" "ws://127.0.0.1:"
  assert_contains "$(jq -r .connect.url <<<"$out")" "BidiGenerateContentConstrained"
  # the browser gets where to connect and with what, nothing it could change
  _tk_absent "$out" "$TK_KEY"
  _tk_absent "$out" "systemInstruction"
  _tk_absent "$out" "functionDeclarations"
  # Google was asked once, with the key in its header and the whole setup
  # fixed in the token: no field mask, so the browser's own setup is ignored
  local g; g="$(cat "$T/google.log")"
  assert_eq "$(wc -l <"$T/google.log" | tr -d ' ')" "1"
  assert_eq "$(jq -r .path <<<"$g")" "/v1beta/auth_tokens"
  assert_eq "$(jq -r .key <<<"$g")" "$TK_KEY"
  assert_eq "$(jq -r '.body.uses' <<<"$g")" "1"
  assert_eq "$(jq -r '.body | has("fieldMask")' <<<"$g")" "false"
  local s='.body.bidiGenerateContentSetup'
  assert_eq "$(jq -r "$s.model" <<<"$g")" "models/gemini-4-live"
  assert_eq "$(jq -r "$s.generationConfig.responseModalities | join(\",\")" <<<"$g")" "AUDIO"
  assert_eq "$(jq -r "$s.generationConfig.speechConfig.voiceConfig.prebuiltVoiceConfig.voiceName" <<<"$g")" "Kore"
  assert_eq "$(jq -c "$s | [has(\"inputAudioTranscription\"), has(\"outputAudioTranscription\")]" <<<"$g")" "[true,true]"
  assert_eq "$(jq -r "[$s.tools[0].functionDeclarations[].name] | join(\" \")" <<<"$g")" \
    "list_backlog show_item list_pages read_page list_open_prs draft_item list_decisions read_decision propose_answer confirm_answer in_flight send_note"
  assert_eq "$(jq -r "$s.tools[0].functionDeclarations[1].parameters.type" <<<"$g")" "OBJECT"
  assert_contains "$(jq -r "$s.systemInstruction.parts[0].text" <<<"$g")" 'the lead of the product "widget"'
  # short-lived: a minute to start, the session's ten minutes to talk
  local now exp new; now="$(date -u +%s)"
  exp="$(date -u -d "$(jq -r .body.expireTime <<<"$g")" +%s)"; new="$(date -u -d "$(jq -r .body.newSessionExpireTime <<<"$g")" +%s)"
  [ $((exp - now)) -le 600 ] && [ $((exp - now)) -ge 590 ] || _tk_fail "expireTime is $((exp - now)) s away, want 600"
  [ $((new - now)) -le 60 ] || _tk_fail "newSessionExpireTime is $((new - now)) s away, want at most 60"
  # the key is in neither the page, the status nor the dashboard's log
  _tk_absent "$(curl -sf "http://127.0.0.1:$DASH_PORT/talk")" "$TK_KEY"
  _tk_absent "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status")" "$TK_KEY"
  _tk_absent "$(cat "$T/dash.log")" "$TK_KEY"
  _tk_down
}

test_talk_grant_needs_the_control_token_and_a_trusted_host() {
  _tk_boot
  local b='{"ws":"alpha","product":"widget"}'
  assert_eq "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -d "$b" "http://127.0.0.1:$DASH_PORT/api/talk/grant")" "403"
  assert_eq "$(_tk_post grant "$b" -H 'x-cel-csrf: wrong-token-wrong-token-wrong-token')" "403"
  assert_eq "$(_tk_post grant "$b" -H 'Host: evil.example')" "403"
  assert_eq "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/talk/grant")" "404"
  [ ! -s "$T/google.log" ] || _tk_fail "Google was asked for a token: $(cat "$T/google.log")"
  _tk_down
}

test_talk_without_a_key_says_what_to_do() {
  TK_NO_KEY=1 _tk_boot
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"widget"}')" "503"
  assert_eq "$(jq -r .line "$T/out")" "Talk needs a Google Gemini key on this box: put GEMINI_API_KEY=... in a workspace's env.local, then run cel dash --restart."
  local st; st="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha")"
  assert_eq "$(jq -r .configured <<<"$st")" "false"
  assert_contains "$(jq -r .line <<<"$st")" "GEMINI_API_KEY"
  assert_eq "$(_tk_post check '{}')" "503"
  [ ! -s "$T/google.log" ] || _tk_fail "Google was asked without a key"
  _tk_down
}

test_talk_refuses_a_key_google_rejects_and_a_product_with_no_lead() {
  _tk_boot
  echo deny > "$T/google.mode"
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"widget"}')" "502"
  assert_contains "$(jq -r .line "$T/out")" "Google refused the key on this box"
  _tk_absent "$(cat "$T/out")" "$TK_KEY"
  : > "$T/google.mode"
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"plain"}')" "409"
  assert_contains "$(jq -r .line "$T/out")" "plain has no lead to hand a talk to"
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"nope"}')" "404"
  assert_eq "$(_tk_post grant '{"ws":"beta","product":"widget"}')" "404"
  _tk_down
}

test_talk_tools_read_only_their_own_product() {
  _tk_boot
  local id r; id="$(_tk_grant)"
  r="$(_tk_tool "$id" list_backlog '{}')"
  assert_eq "$(jq -c '[.items[] | [.id, .title]]' <<<"$r")" '[["b1","Widget sign-in"]]'
  assert_eq "$(jq -r .title <<<"$(_tk_tool "$id" show_item '{"id":"b1"}')")" "Widget sign-in"
  assert_eq "$(jq -c .pages <<<"$(_tk_tool "$id" list_pages '{}')")" '["product/plan.md"]'
  assert_contains "$(jq -r .text <<<"$(_tk_tool "$id" read_page '{"name":"product/plan.md"}')")" "Ship the sign-in first."
  # another product: named outright, or reached by its page's name or a path
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" list_backlog '{"product":"gadget"}')")" "This talk is about widget; gadget is not open to it"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" show_item '{"id":"b1","product":"gadget"}')")" "gadget is not open to it"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" read_page '{"name":"product/gadget-plan.md"}')")" "widget has no page named"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" read_page '{"name":"../../gadget/pages/gadget-plan.md"}')")" "widget has no page named"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" show_item '{"id":"b1; rm -rf /"}')")" "An item id looks like b12."
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" add_item '{"title":"x"}')")" "There is no tool called add_item"
  # a draft is collected for the lead and nothing else: the backlog is as it was
  local before; before="$(sha256sum "$W/.cel/products/widget/backlog.yaml" "$W/.cel/products/widget/backlog.log.jsonl")"
  r="$(_tk_tool "$id" draft_item '{"title":"Magic link","why":"passwords get lost","criteria":["a link signs in once"]}')"
  assert_eq "$(jq -r .drafted <<<"$r")" "1"
  assert_contains "$(jq -r .note <<<"$r")" "Nothing was added to the backlog"
  assert_eq "$(jq -c '.drafts | map(.title)' "$T/out")" '["Magic link"]'
  assert_eq "$(sha256sum "$W/.cel/products/widget/backlog.yaml" "$W/.cel/products/widget/backlog.log.jsonl")" "$before"
  assert_eq "$( (cd "$W" && "$CEL_ROOT/bin/cel" backlog list --product widget --json) | jq -c 'map(.title)')" '["Widget sign-in"]'
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" draft_item '{"title":"x","product":"gadget","why":"y"}')")" "gadget is not open to it"
  # an unknown session is refused, and so is one that has ended
  assert_eq "$(_tk_post tool '{"session":"00000000","calls":[]}')" "404"
  _tk_post end "{\"session\":\"$id\",\"transcript\":[]}" >/dev/null
  assert_eq "$(_tk_post tool "{\"session\":\"$id\",\"calls\":[{\"id\":\"c\",\"name\":\"list_backlog\",\"args\":{}}]}")" "410"
  _tk_down
}

test_talk_ending_mails_the_lead_once_and_keeps_the_transcript() {
  _tk_boot
  local id; id="$(_tk_grant)"
  _tk_tool "$id" draft_item '{"title":"Magic link","why":"passwords get lost","criteria":["a link signs in once","an old link says so"]}' >/dev/null
  local end="{\"session\":\"$id\",\"transcript\":[{\"who\":\"owner\",\"text\":\"Can we drop passwords?\"},{\"who\":\"model\",\"text\":\"I have drafted a magic link item.\"}]}"
  assert_eq "$(_tk_post end "$end")" "200"
  local file; file="$(jq -r .file "$T/out")"
  assert_contains "$file" "$W/.cel/products/widget/lead/talks/"
  assert_contains "$(cat "$file")" "Owner: Can we drop passwords?"
  assert_contains "$(cat "$file")" "1. Magic link"
  # a second end (a retry, another tab) sends nothing more
  assert_eq "$(_tk_post end "$end")" "200"
  local mail; mail="$(jq -c 'select(.to == "widget-lead")' "$T/inbox/alpha.jsonl")"
  assert_eq "$(printf '%s\n' "$mail" | grep -c .)" "1"
  assert_eq "$(jq -r .from <<<"$mail")" "talk"
  local msg; msg="$(jq -r .message <<<"$mail")"
  assert_contains "$msg" "TALK $id: the owner talked widget through by voice"
  assert_contains "$msg" "cel talk reply $id --file <answer.md>"
  assert_contains "$msg" "1. Magic link"
  assert_contains "$msg" "   - an old link says so"
  assert_contains "$msg" "Owner: Can we drop passwords?"
  assert_contains "$msg" "Voice: I have drafted a magic link item."
  assert_contains "$msg" "$file"
  _tk_down
}

# Two Ends at once (two tabs, a retry racing the first): the talk is marked
# ended under its lock before the handoff, so the lead is mailed once.
test_talk_two_ends_at_once_mail_the_lead_once() {
  _tk_boot
  local id i; id="$(_tk_grant)"
  _tk_tool "$id" draft_item '{"title":"Magic link","why":"passwords get lost"}' >/dev/null
  local end="{\"session\":\"$id\",\"transcript\":[{\"who\":\"owner\",\"text\":\"Can we drop passwords?\"}]}"
  # each End in the background; waited for by pid (a bare wait would wait
  # for the Google stand-in too, which never ends)
  local pids=()
  for i in 1 2 3; do TK_OUT="$T/end.$i" _tk_post end "$end" >"$T/code.$i" & pids+=($!); done
  wait "${pids[@]}"
  assert_eq "$(cat "$T/code.1" "$T/code.2" "$T/code.3" | tr -d '\n')" "200200200"
  assert_eq "$(jq -c 'select(.to == "widget-lead")' "$T/inbox/alpha.jsonl" | grep -c .)" "1"
  # and a draft that arrives once the talk has ended is not kept
  assert_eq "$(_tk_post tool "{\"session\":\"$id\",\"calls\":[]}")" "410"
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/session?id=$id" | jq -c '.drafts | map(.title)')" '["Magic link"]'
  _tk_down
}

# The lead answers a talk with `cel talk reply`: kept beside that talk's
# transcript, shown on the Talk screen for that talk and no other, and told
# to the owner as one routine notice per product.
test_talk_reply_shows_on_its_own_talk_and_files_a_routine_notice() {
  _tk_boot
  local a b id
  a="$(_tk_grant)"; b="$(_tk_grant)"
  for id in "$a" "$b"; do
    _tk_post end "{\"session\":\"$id\",\"transcript\":[{\"who\":\"owner\",\"text\":\"Talk $id\"}]}" >/dev/null
  done
  local session="http://127.0.0.1:$DASH_PORT/api/talk/session?id="
  assert_eq "$(curl -sf "$session$a" | jq -r .reply)" "null"
  printf 'Added b3 Magic link at rank 1.\nLeft out the export idea: b2 covers it.\n' > "$T/answer.md"
  ( cd "$W" && "$CEL_ROOT/bin/cel" talk reply "$a" --file "$T/answer.md" --product widget ) 2>"$T/err" || { cat "$T/err"; return 1; }
  assert_eq "$(curl -sf "$session$a" | jq -r .reply.text)" "$(cat "$T/answer.md")"
  assert_eq "$(curl -sf "$session$a" | jq -r .reply.by)" "owner"
  assert_eq "$(curl -sf "$session$b" | jq -r .reply)" "null"
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha" \
    | jq -r --arg a "$a" '.products[] | select(.name == "widget") | .talks[] | select(.id == $a) | .reply.text')" "$(cat "$T/answer.md")"
  # one routine notice for the owner, grouped per product, never a question
  local n; n="$(jq -c 'select(.kind == "decision" and .notice == "talk")' "$T/inbox/alpha.jsonl")"
  assert_eq "$(printf '%s\n' "$n" | grep -c .)" "1"
  assert_eq "$(jq -r .routine <<<"$n")" "true"
  assert_eq "$(jq -c .options <<<"$n")" "[]"
  assert_eq "$(jq -r .group_key <<<"$n")" "talk:widget"
  assert_eq "$(jq -r .title <<<"$n")" "Talk $a (widget): Added b3 Magic link at rank 1."
  assert_eq "$( (cd "$W" && "$CEL_ROOT/bin/cel" decide list --json) | jq -s 'map(select(.routine != true)) | length')" "0"
  # a talk the product does not have, or one of another product's, is refused
  if ( cd "$W" && "$CEL_ROOT/bin/cel" talk reply 00000000 --text x --product widget ) 2>"$T/err"; then echo "a reply to no talk was kept"; return 1; fi
  assert_contains "$(cat "$T/err")" "widget has no talk 00000000"
  if ( cd "$W" && "$CEL_ROOT/bin/cel" talk reply "$b" --text x --product gadget ) 2>"$T/err"; then echo "gadget answered widget's talk"; return 1; fi
  assert_contains "$(cat "$T/err")" "gadget has no talk $b"
  assert_eq "$(curl -sf "$session$b" | jq -r .reply)" "null"
  # CEL_DASH_SHOTS: the answered talk on the Talk and Decisions screens, as
  # the dash-app tests keep theirs
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then
    local chrome s
    chrome="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
    for s in talk decisions; do
      # bounded, so a browser that hangs cannot outlive the test
      timeout -k 2 60 "$chrome" --headless --no-sandbox --disable-gpu --hide-scrollbars --window-size=1280,900 --virtual-time-budget=6000 \
        --screenshot="$CEL_DASH_SHOTS/talk-reply-$s.png" "http://127.0.0.1:$DASH_PORT/$s?ws=alpha" >/dev/null 2>&1 || true
    done
  fi
  _tk_down
}

test_talk_spend_is_counted_at_grant_and_refused_past_the_cap() {
  TK_CONFIG='  monthly_cap_usd: 0.5
' _tk_boot
  local st; st="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status")"
  assert_eq "$(jq -r .budget.rate <<<"$st")" "0.023"
  assert_contains "$(jq -r .budget.rate_source <<<"$st")" "https://ai.google.dev/gemini-api/docs/pricing"
  local a b; a="$(_tk_grant)"; b="$(_tk_grant)"
  # two ten-minute grants are USD 0.46 of 0.50: a third could pass the cap
  assert_eq "$(jq -r .used <<<"$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status" | jq .budget)")" "0.46"
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"widget"}')" "402"
  local reset; reset="$(date -u -d "$(date -u +%Y-%m-01) +1 month" '+%-d %B %Y')"
  assert_eq "$(jq -r .line "$T/out")" "Talk is off until $reset: this month's voice spend is USD 0.46 of its USD 0.50 cap, and a talk can cost up to USD 0.23."
  assert_eq "$(wc -l <"$T/google.log" | tr -d ' ')" "2"
  # an End right after the grant refunds nothing yet: the talk's token could
  # still open a session for its first minute (the refund waits for the
  # sweep; test_talk_settles_and_hands_over_on_the_server_clock)
  _tk_post end "{\"session\":\"$a\",\"transcript\":[]}" >/dev/null
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status" | jq -r .budget.used)" "0.46"
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"widget"}')" "402"
  : "$b"
  _tk_down
}

# Grants asked at once against a cap that fits one: the cap check and the
# reservation are one step under the ledger's lock, taken before Google is
# asked, so exactly one passes. A mint Google refuses is refunded.
test_talk_grants_at_once_pass_a_cap_that_fits_one_and_a_failed_mint_is_refunded() {
  TK_CONFIG='  monthly_cap_usd: 0.3
' _tk_boot
  local ledger="$T/state/talk/spend.jsonl" used="http://127.0.0.1:$DASH_PORT/api/talk/status"
  echo deny > "$T/google.mode"
  assert_eq "$(_tk_post grant "$TK_OWNER")" "502"
  assert_eq "$(jq -sc 'map([.kind, .usd])' "$ledger")" '[["grant",0.23],["refund",-0.23]]'
  assert_eq "$(curl -sf "$used" | jq -r .budget.used)" "0"
  [ ! -e "$T/state/talk/sessions" ] || assert_eq "$(ls "$T/state/talk/sessions" | grep -c '\.json$' || true)" "0"
  echo slow > "$T/google.mode"
  local i
  local pids=()
  for i in 1 2 3 4 5; do TK_OUT="$T/grant.$i" _tk_post grant "$TK_OWNER" >"$T/code.$i" & pids+=($!); done
  wait "${pids[@]}"
  assert_eq "$(for i in 1 2 3 4 5; do cat "$T/code.$i"; echo; done | sort | uniq -c | awk '{print $1 "x" $2}' | tr '\n' ' ')" "1x200 4x402 "
  for i in 1 2 3 4 5; do
    [ "$(cat "$T/code.$i")" = 402 ] || continue
    assert_contains "$(jq -r .line "$T/grant.$i")" "this month's voice spend is USD 0.23 of its USD 0.30 cap, and a talk can cost up to USD 0.23."
  done
  # Google was asked for the refused one and the one that passed, no more
  assert_eq "$(wc -l <"$T/google.log" | tr -d ' ')" "2"
  assert_eq "$(curl -sf "$used" | jq -r .budget.used)" "0.23"
  _tk_down
}

# The clock-bound half of spend and handoff, on a clock the test moves: an
# End's refund waits out the token's start window; a talk nobody ended is
# settled after its expiry to what the server heard and handed to the lead
# once, marked as ended without End; drafts written at once all keep, and
# none is kept after the end.
test_talk_settles_and_hands_over_on_the_server_clock() {
  local T; T="$(mktemp -d)"
  mkdir -p "$T/ws" && printf 'name: alpha\nproducts:\n  - {name: widget, repos: [widget], lead: true}\n' > "$T/ws/workspace.yaml"
  printf 'talk:\n  provider: fake\n  session_minutes: 10\n' > "$T/config.yaml"
  cat >"$T/clock.mjs" <<JS
import { createTalk } from '$CEL_ROOT/tools/dash/talk.mjs';
import { execFile } from 'node:child_process';
import { readFileSync } from 'node:fs';
const mails = [];
const run = (cmd, args) => new Promise((resolve) => {
  if (cmd.endsWith('/cel')) { if (args[0] === 'inbox') mails.push(args[3]); return resolve(args[0] === 'inbox' ? 'id1' : '[]'); }
  execFile(cmd, args, (e, out) => resolve(e ? null : out));
});
let t = Date.parse('2026-12-07T10:00:00Z');
const fake = {
  name: 'fake', label: 'Fake voice', configured: () => true, missingLine: 'no fake key', usdPerMinute: 0.01, rateSource: 'a test', startMs: 60000,
  explainClose: () => null,
  grant: async (cfg, minutes) => ({ connect: { url: 'fake://voice', token: 't' }, expiresAt: new Date(t + minutes * 60000).toISOString() }),
  check: async () => ({ ok: true }),
};
const talk = createTalk({ run, CEL: () => '/x/cel', CEL_ROOT: '$CEL_ROOT', STATE_DIR: '$T/state', now: () => t,
  workspaces: () => [{ name: 'alpha', wsdir: '$T/ws' }], openPrs: async () => [], providers: { gemini: { ...fake, name: 'gemini' }, fake }, configFile: () => '$T/config.yaml' });
const call = async (method, url, body) => {
  let code; let out = '';
  const res = { writeHead(c) { code = c; return this; }, end(b) { out = b || ''; return this; } };
  await talk.handle({ method, url, headers: { 'sec-fetch-site': 'same-origin', 'sec-fetch-mode': 'cors', 'user-agent': 'Mozilla/5.0 Chrome/150' } }, res, async () => body);
  return { code, body: out ? JSON.parse(out) : null };
};
const owner = { ws: 'alpha', product: 'widget', webdriver: false, activated: true };
const used = async () => (await call('GET', '/api/talk/status')).body.budget.used;
const session = async (id) => (await call('GET', '/api/talk/session?id=' + id)).body;
const draft = (id, title) => call('POST', '/api/talk/tool', { session: id, calls: [{ id: 'c', name: 'draft_item', args: { title, why: 'w' } }] });
const out = {};
// an End 5 s after the grant: nothing back until the token's start window is past
const a = (await call('POST', '/api/talk/grant', owner)).body.session;
t += 5000;
await call('POST', '/api/talk/end', { session: a, transcript: [] });
out.endEarly = await used();
t += 30000; out.inWindow = await used();
t += 30000; out.pastWindow = await used();
// two drafts at once both keep; one after the end does not
const b = (await call('POST', '/api/talk/grant', owner)).body.session;
await Promise.all([draft(b, 'One'), draft(b, 'Two')]);
out.drafts = (await session(b)).drafts.map((d) => d.title).sort();
t += 120000;
await call('POST', '/api/talk/alive', { session: b, transcript: [{ who: 'owner', text: 'Export to CSV, please.' }] });
// the tab dies here: no End. Before expiry and its minute of grace, nothing
t += 8 * 60000;
out.beforeExpiry = { used: await used(), mails: mails.length };
t += 2 * 60000;
out.afterExpiry = { used: await used(), mails: mails.length };
await call('GET', '/api/talk/status');
await talk.sweep();
const s = await session(b);
out.swept = { used: await used(), mails: mails.length, unended: s.unended, sent: s.sent, late: (await draft(b, 'Late')).body };
out.mail = mails[0];
out.file = readFileSync(s.file, 'utf8');
console.log(JSON.stringify(out));
JS
  local out; out="$(node "$T/clock.mjs")" || { rm -rf "$T"; return 1; }
  local ledger; ledger="$(cat "$T/state/talk/spend.jsonl")"
  rm -rf "$T"
  # 0.1 a talk at 0.01 a minute; an early End settles to one minute only
  # once the window has passed
  assert_eq "$(jq -c '[.endEarly, .inWindow, .pastWindow]' <<<"$out")" "[0.1,0.1,0.01]"
  assert_eq "$(jq -c .drafts <<<"$out")" '["One","Two"]'
  # talk b, granted at 1 min 5 s, was last heard 2 min later; it expires 10
  # min after its grant and is swept a minute past that: counted to 2 + 2 min
  assert_eq "$(jq -c .beforeExpiry <<<"$out")" '{"used":0.11,"mails":0}'
  assert_eq "$(jq -c .afterExpiry <<<"$out")" '{"used":0.05,"mails":1}'
  assert_eq "$(jq -c '.swept | [.used, .mails, .unended, .sent]' <<<"$out")" '[0.05,1,true,"id1"]'
  assert_eq "$(jq -r .swept.late.line <<<"$out")" "This talk has ended."
  assert_contains "$(jq -r .mail <<<"$out")" "It ended without End"
  assert_contains "$(jq -r .mail <<<"$out")" "Owner: Export to CSV, please."
  assert_contains "$(jq -r .mail <<<"$out")" ". One"
  assert_contains "$(jq -r .mail <<<"$out")" ". Two"
  assert_contains "$(jq -r .file <<<"$out")" "It ended without End"
  assert_eq "$(jq -sc '[.[] | select(.kind == "settle") | .minutes]' <<<"$ledger")" "[1,4]"
}

test_talk_a_close_the_owner_must_act_on_reads_as_one_plain_line() {
  _tk_boot
  local id; id="$(_tk_grant)"
  assert_eq "$(_tk_post end "{\"session\":\"$id\",\"transcript\":[],\"close\":{\"code\":1011,\"reason\":\"Your prepayment credits are depleted. Please go to AI Studio at https://ai.studio/projects to manage your project and billing.\"}}")" "200"
  assert_eq "$(jq -r .line "$T/out")" "The Google key has no credit left, so Talk cannot run: add credit in Google AI Studio (https://ai.studio/projects), then try again."
  # nothing was said, so nothing goes to the lead
  assert_eq "$(jq -r .file "$T/out")" "null"
  assert_eq "$(jq -c 'select(.to == "widget-lead")' "$T/inbox/alpha.jsonl" 2>/dev/null)" ""
  id="$(_tk_grant)"
  _tk_post end "{\"session\":\"$id\",\"transcript\":[],\"close\":{\"code\":1000,\"reason\":\"\"}}" >/dev/null
  assert_eq "$(jq -r .line "$T/out")" "null"
  _tk_down
}

# The adapter seam: a provider that is not Gemini runs the same grant, tools
# and handoff, with no change to anything but the provider it is given.
test_talk_runs_on_any_provider_behind_the_adapter() {
  local T; T="$(mktemp -d)"
  mkdir -p "$T/ws" && printf 'name: alpha\nproducts:\n  - {name: widget, repos: [widget], lead: true}\n' > "$T/ws/workspace.yaml"
  printf 'talk:\n  provider: fake\n' > "$T/config.yaml"
  cat >"$T/fake.mjs" <<JS
import { createTalk } from '$CEL_ROOT/tools/dash/talk.mjs';
import { execFile } from 'node:child_process';
const ran = [];
const run = (cmd, args) => new Promise((resolve) => {
  ran.push([cmd.split('/').pop(), ...args.slice(0, 2)].join(' '));
  if (cmd.endsWith('/cel')) return resolve(args[0] === 'inbox' ? 'id1' : '[]');
  execFile(cmd, args, (e, out) => resolve(e ? null : out));
});
const granted = [];
const fake = {
  name: 'fake', label: 'Fake voice', configured: () => true, missingLine: 'no fake key', usdPerMinute: 0.01, rateSource: 'a test', startMs: 60000,
  explainClose: (code) => (code === 4000 ? 'fake says no' : null),
  grant: async (cfg, minutes) => { granted.push({ cfg, minutes }); return { connect: { url: 'fake://voice', token: 't' }, expiresAt: new Date(Date.now() + minutes * 60000).toISOString() }; },
  check: async () => ({ ok: true }),
};
const talk = createTalk({ run, CEL: () => '/x/cel', CEL_ROOT: '$CEL_ROOT', STATE_DIR: '$T/state',
  workspaces: () => [{ name: 'alpha', wsdir: '$T/ws' }], openPrs: async () => [], providers: { gemini: { ...fake, name: 'gemini' }, fake }, configFile: () => '$T/config.yaml' });
const call = async (method, url, body) => {
  let code; let out = '';
  const res = { writeHead(c) { code = c; return this; }, end(b) { out = b || ''; return this; } };
  await talk.handle({ method, url, headers: { 'sec-fetch-site': 'same-origin', 'sec-fetch-mode': 'cors', 'user-agent': 'Mozilla/5.0 Chrome/150' } }, res, async () => body);
  return { code, body: out ? JSON.parse(out) : null };
};
const g = await call('POST', '/api/talk/grant', { ws: 'alpha', product: 'widget', webdriver: false, activated: true });
const t = await call('POST', '/api/talk/tool', { session: g.body.session, calls: [{ id: 'c', name: 'draft_item', args: { title: 'A', why: 'B' } }] });
const e = await call('POST', '/api/talk/end', { session: g.body.session, transcript: [{ who: 'owner', text: 'hi' }], close: { code: 4000 } });
console.log(JSON.stringify({ grant: g.code, provider: g.body.provider, url: g.body.connect.url, usd: g.body.budget.session_usd, tools: granted[0].cfg.tools.map((x) => x.name).length,
  drafted: t.body.responses[0].response.drafted, end: e.code, line: e.body.line, mailed: ran.filter((r) => r.startsWith('cel inbox')).length }));
JS
  local out; out="$(node "$T/fake.mjs")"
  rm -rf "$T"
  assert_eq "$out" '{"grant":200,"provider":"fake","url":"fake://voice","usd":0.1,"tools":12,"drafted":1,"end":200,"line":"fake says no","mailed":1}'
}

# DECISIONS BY VOICE (docs/talk.md): the owner's own talk reads his cards
# from the real `cel decide list` and records an answer through the real
# `cel decide answer --voice`, from the dashboard's own process, only once
# the page heard the read-back and then his yes. tests/dash-talk-voice.test.sh
# has the tools' every case on a clock the test moves.
TK_CTX="The launch screens need a style before the beta, and the beta waits on it. Option one ships today and looks plain; option two takes a day and looks finished. I recommend two; if nobody answers, the beta slips."
_tk_ask() { # <asker> <title> [cel decide ask args...] -> the decision's id
  local asker="$1" title="$2"; shift 2
  ( cd "$W" && CEL_INBOX_ME="$asker" "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$TK_CTX" --title "$title" "$@" 2>/dev/null )
}
_tk_said() { # <session> <tool> <args-json> <transcript-json> [lines heard in all] -> the one response, the call made with what the page heard
  local code
  code="$(_tk_post tool "{\"session\":\"$1\",\"transcript\":$4,${5:+\"heard\":$5,}\"calls\":[{\"id\":\"c1\",\"name\":\"$2\",\"args\":$3}]}")"
  [ "$code" = 200 ] || { _tk_fail "the tool call answered $code: $(cat "$T/out")"; return 1; }
  jq -c '.responses[0].response' "$T/out"
}
_tk_resolutions() { jq -c 'select(.kind == "resolution")' "$T/inbox/alpha.jsonl" 2>/dev/null || true; }

test_talk_records_the_owners_answer_by_voice_after_the_read_back_and_his_yes() {
  _tk_boot
  local d id r heard tok rb
  d="$(_tk_ask widget-orch "Pick a style" --option "flat::quick" --option "glossy::pretty" --recommend 2 \
    --happened "The launch screens need a style before the beta." --choice "Flat or glossy for the launch screens?" \
    --effect "1::ships today and looks plain" --effect "2::takes a day and looks finished" --if-ignored "The beta slips a day.")"
  [[ "$d" =~ ^[0-9]{10,25}$ ]] || _tk_fail "no decision was filed: $d"
  id="$(_tk_grant)"
  # the card whole, in plain English, as the real cel decide list has it
  r="$(_tk_tool "$id" read_decision "{\"id\":\"$d\"}")"
  assert_contains "$(jq -r .read <<<"$r")" "What happened: The launch screens need a style before the beta."
  assert_contains "$(jq -r .read <<<"$r")" "The choice: Flat or glossy for the launch screens?"
  assert_contains "$(jq -r .read <<<"$r")" 'Option 2, "glossy": takes a day and looks finished (the tradeoff: pretty).'
  assert_contains "$(jq -r .read <<<"$r")" 'widget-orch recommends option 2, "glossy".'
  assert_contains "$(jq -r .read <<<"$r")" "If nobody answers: The beta slips a day."
  # a long talk: the page sends its last eight lines (each at most 1500
  # characters) and how many it heard, and the server still reads his yes
  heard="$(jq -nc '[range(7) | {who: (if . % 2 == 0 then "model" else "owner" end), text: ("words " * 300)[0:1500]}] + [{who: "owner", text: "Glossy, option two."}]')"
  r="$(_tk_said "$id" propose_answer "{\"id\":\"$d\",\"option\":2,\"label\":\"glossy\"}" "$heard" 4000)"
  tok="$(jq -r .token <<<"$r")"; rb="$(jq -r .read_back <<<"$r")"
  assert_eq "$rb" 'You are answering "Pick a style": Flat or glossy for the launch screens. Your answer is option 2, "glossy": takes a day and looks finished. Shall I record it as your answer?'
  assert_eq "$(_tk_resolutions)" ""
  # read back, and no yes from him yet: nothing is recorded
  heard="$(jq -c --arg rb "$rb" '(. + [{who: "model", text: $rb}])[-8:]' <<<"$heard")"
  assert_contains "$(_tk_said "$id" confirm_answer "{\"token\":\"$tok\"}" "$heard" 4001 | jq -r .error)" "He has not answered the read-back yet"
  assert_eq "$(_tk_resolutions)" ""
  # his yes: recorded once, by the owner, by voice, in this talk
  heard="$(jq -c '(. + [{who: "owner", text: "Yes, record it."}])[-8:]' <<<"$heard")"
  assert_eq "$(_tk_said "$id" confirm_answer "{\"token\":\"$tok\"}" "$heard" 4002 | jq -r .recorded)" "true"
  assert_eq "$(_tk_resolutions | jq -r '[.ref, .by, .via, .talk, .answer] | join(" ")')" "$d owner voice $id glossy"
  assert_contains "$(jq -r 'select(.to == "widget-orch") | .message' "$T/inbox/alpha.jsonl")" \
    "ANSWER to \"Pick a style\": glossy (decision $d, from owner by voice in talk $id)"
  # the token records once
  assert_contains "$(_tk_said "$id" confirm_answer "{\"token\":\"$tok\"}" "$heard" 4002 | jq -r .error)" "No answer waits for his yes"
  assert_eq "$(_tk_resolutions | grep -c .)" "1"
  # his spoken note reaches the lead as one message from him
  assert_eq "$(_tk_tool "$id" send_note '{"to":"lead","text":"Ship glossy first."}' | jq -r .sent)" "widget-lead"
  local note; note="$(jq -c 'select(.to == "widget-lead")' "$T/inbox/alpha.jsonl")"
  assert_eq "$(printf '%s\n' "$note" | grep -c .)" "1"
  assert_eq "$(jq -r .from <<<"$note")" "owner"
  assert_eq "$(jq -r .message <<<"$note")" "NOTE from the owner, by voice (talk $id): Ship glossy first."
  _tk_down
}

test_talk_never_answers_without_his_yes_nor_a_decide_first_card_nor_for_a_test_or_an_agent() {
  _tk_boot
  local d f todo id other test r tok rb heard out
  local where="on the dashboard's Decisions screen (/decisions), in Focus Flow or from your shell"
  d="$(_tk_ask widget-orch "Pick a style" --option "flat::quick" --option "glossy::pretty")"
  f="$(_tk_ask widget-orch "Keep nightly backups" --option "keep::safe" --option "stop::cheaper" --decide-first)"
  todo="$( (cd "$W" && CEL_INBOX_ME=widget-orch "$CEL_ROOT/bin/cel" decide todo --workspace alpha --title "Add the payments key" \
    --happened "Production payments need the live key, and only the owner holds it." 2>/dev/null) )"
  [[ "$f" =~ ^[0-9]{10,25}$ && "$todo" =~ ^[0-9]{10,25}$ ]] || _tk_fail "cards not filed: $f $todo"
  id="$(_tk_grant)"
  # a decide-first card: one line saying where to answer it, and nothing more
  assert_eq "$(_tk_tool "$id" propose_answer "{\"id\":\"$f\",\"option\":1,\"label\":\"keep\"}" | jq -r .error)" \
    "This one is decide-first (backups, secrets and network rules, new personal data or legal wording), so it is never answered by voice: answer it $where."
  assert_eq "$(_tk_tool "$id" read_decision "{\"id\":\"$f\"}" | jq -c '[.decide_first, .by_voice]')" '[true,false]'
  assert_contains "$(_tk_tool "$id" propose_answer "{\"id\":\"$todo\",\"option\":1,\"label\":\"x\"}" | jq -r .error)" "This is a to-do, not a choice"
  # the label he heard must still be the option's (#453)
  assert_eq "$(_tk_tool "$id" propose_answer "{\"id\":\"$d\",\"option\":2,\"label\":\"shiny\"}" | jq -r .error)" \
    "The question changed: option 2 of $d is now \"glossy\", not \"shiny\". Read the card to him again and let him choose."
  heard='[{"who":"owner","text":"Glossy."}]'
  r="$(_tk_said "$id" propose_answer "{\"id\":\"$d\",\"option\":2,\"label\":\"glossy\"}" "$heard")"
  tok="$(jq -r .token <<<"$r")"; rb="$(jq -r .read_back <<<"$r")"
  # a voice that did not read the option back, then a yes: refused
  assert_contains "$(_tk_said "$id" confirm_answer "{\"token\":\"$tok\"}" '[{"who":"owner","text":"Glossy."},{"who":"model","text":"Okay."},{"who":"owner","text":"Yes."}]' | jq -r .error)" \
    'Your last words did not read back option 2, "glossy"'
  # a token of another talk is no token here
  other="$(_tk_grant)"
  assert_contains "$(_tk_said "$other" confirm_answer "{\"token\":\"$tok\"}" "$(jq -c --arg rb "$rb" '. + [{who: "model", text: $rb}, {who: "owner", text: "Yes."}]' <<<"$heard")" | jq -r .error)" \
    "No answer waits for his yes"
  # he says no: refused, and that read-back is spent - a later yes records nothing
  heard="$(jq -c --arg rb "$rb" '. + [{who: "model", text: $rb}, {who: "owner", text: "No, wait."}]' <<<"$heard")"
  assert_contains "$(_tk_said "$id" confirm_answer "{\"token\":\"$tok\"}" "$heard" | jq -r .error)" 'He did not say yes ("No, wait.")'
  heard="$(jq -c '. + [{who: "owner", text: "Yes."}]' <<<"$heard")"
  assert_contains "$(_tk_said "$id" confirm_answer "{\"token\":\"$tok\"}" "$heard" | jq -r .error)" "No answer waits for his yes"
  # the question changes between the read-back and his yes: refused (#453)
  heard='[{"who":"owner","text":"Glossy."}]'
  r="$(_tk_said "$id" propose_answer "{\"id\":\"$d\",\"option\":2,\"label\":\"glossy\"}" "$heard")"
  tok="$(jq -r .token <<<"$r")"; rb="$(jq -r .read_back <<<"$r")"
  _tk_ask widget-orch "Pick a style" --option "flat::quick" --option "matte::calm" >/dev/null
  heard="$(jq -c --arg rb "$rb" '. + [{who: "model", text: $rb}, {who: "owner", text: "Yes."}]' <<<"$heard")"
  assert_eq "$(_tk_said "$id" confirm_answer "{\"token\":\"$tok\"}" "$heard" | jq -r .error)" \
    "The question changed: option 2 of $d is now \"matte\", not \"glossy\". Read the card to him again and let him choose."
  # a test talk (a script, an agent) reads, but answers nothing and sends nothing
  TK_SCRIPT=1 _tk_post grant "$TK_OWNER" >/dev/null; test="$(jq -r .session "$T/out")"
  assert_eq "$(jq -r .test "$T/out")" "true"
  assert_eq "$(_tk_tool "$test" read_decision "{\"id\":\"$d\"}" | jq -r .id)" "$d"
  local refused="This is a test talk, not the owner's own: only his own talk on the dashboard answers a decision or sends a note. Nothing was recorded or sent."
  assert_eq "$(_tk_tool "$test" propose_answer "{\"id\":\"$d\",\"option\":1,\"label\":\"flat\"}" | jq -r .error)" "$refused"
  assert_eq "$(_tk_tool "$test" confirm_answer "{\"token\":\"$tok\"}" | jq -r .error)" "$refused"
  assert_eq "$(_tk_tool "$test" send_note '{"to":"lead","text":"From a script."}' | jq -r .error)" "$refused"
  # and the voice path is the dashboard's alone: an agent, or a person's
  # shell, asking cel for it is refused
  out="$( (cd "$W" && CEL_INBOX_ME=widget-orch "$CEL_ROOT/bin/cel" decide answer "$d" --option 1 --label flat --voice "$id") 2>&1)" \
    && _tk_fail "an agent recorded an answer by voice: $out"
  assert_contains "$out" "carries CEL_INBOX_ME"
  out="$( (cd "$W" && CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$d" --option 1 --label flat --voice "$id") 2>&1)" \
    && _tk_fail "a shell recorded an answer by voice: $out"
  assert_contains "$out" "--voice is recorded only by the dashboard's own Talk"
  out="$( (cd "$W" && CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$f" --option 1 --label keep --voice "$id") 2>&1)" \
    && _tk_fail "a decide-first card was answered by voice: $out"
  assert_contains "$out" "is decide-first - it is never answered by voice"
  assert_eq "$(_tk_resolutions)" ""
  assert_eq "$(jq -c 'select(.to == "widget-lead")' "$T/inbox/alpha.jsonl")" ""
  _tk_down
}

# ---- Talk to (docs/talk.md, "Talk to"): the lead, the orchestrator, or core --
TK_LEAD_TOOLS="list_backlog show_item list_pages read_page list_open_prs draft_item list_decisions read_decision propose_answer confirm_answer in_flight send_note"
TK_CORE_TOOLS="list_products list_agents list_backlog show_item list_pages read_page list_open_prs in_flight list_decisions read_decision draft_request"
TK_ORCH_TOOLS="list_backlog show_item list_pages read_page list_open_prs in_flight list_decisions read_decision draft_request"
TK_CORE='{"ws":"alpha","product":"widget","to":"core","webdriver":false,"activated":true}'
TK_ORCH='{"ws":"alpha","product":"widget","to":"orchestrator","webdriver":false,"activated":true}'
_tk_grant_core() { _tk_post grant "$TK_CORE" >/dev/null; jq -r .session "$T/out"; }
_tk_grant_orch() { _tk_post grant "$TK_ORCH" >/dev/null; jq -r .session "$T/out"; }
# `cel talk reply` as an agent: its role, its product (none for core) and its
# mailbox, from outside the workspace, as core stands in none (TK_CWD: from
# there instead, as a product's own agent stands in its workspace)
_tk_reply_as() { # <role> <product-or-empty> <mailbox> <talk reply args...>
  local role="$1" product="$2" box="$3"; shift 3
  ( cd "${TK_CWD:-$T}" && launch_mirror_at "$T/proc" && export CEL_ROLE="$role" CEL_INBOX_ME="$box" \
    && { [ -z "$product" ] || export CEL_PRODUCT="$product"; } && cmd_talk reply "$@" ) 2>&1
}
_tk_state() { sha256sum "$W"/.cel/products/*/backlog.yaml "$W"/.cel/products/*/backlog.log.jsonl; cat "$T/inbox/alpha.jsonl" 2>/dev/null | sha256sum; }

# The status says who each product's talk can be with, and the lead is who a
# grant is for when it names nobody. A grant for core is locked to core's
# prompt and core's tools: they read any product of any workspace and change
# nothing. Who a talk is with is looked up by the server: a name that is not
# one of this product's choices is refused before anything is counted or
# asked of Google. The lead's talk is given none of core's reach.
test_talk_to_core_is_offered_and_locked_to_cores_read_only_tools() {
  _tk_boot
  local st; st="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha")"
  assert_eq "$(jq -c '[.products[] | [.name, (.to | join(","))]]' <<<"$st")" \
    '[["widget","lead,orchestrator,core"],["gadget","lead,orchestrator,core"],["plain","orchestrator,core"]]'
  assert_eq "$(_tk_post grant "$TK_OWNER")" "200"
  assert_eq "$(jq -r .to "$T/out")" "lead"
  local lead; lead="$(jq -r .session "$T/out")"
  assert_eq "$(_tk_post grant "$TK_CORE")" "200"
  assert_eq "$(jq -r .to "$T/out")" "core"
  local id; id="$(jq -r .session "$T/out")"
  local g s='.body.bidiGenerateContentSetup'
  g="$(sed -n 1p "$T/google.log")"
  assert_eq "$(jq -r "[$s.tools[0].functionDeclarations[].name] | join(\" \")" <<<"$g")" "$TK_LEAD_TOOLS"
  g="$(sed -n 2p "$T/google.log")"
  assert_eq "$(jq -r "[$s.tools[0].functionDeclarations[].name] | join(\" \")" <<<"$g")" "$TK_CORE_TOOLS"
  local sys; sys="$(jq -r "$s.systemInstruction.parts[0].text" <<<"$g")"
  assert_contains "$sys" "You are the voice of core"
  assert_contains "$sys" "You only read."
  _tk_absent "$sys" "the lead of the product"
  # who a talk is with is one of this product's choices, by the server's own list
  local bad
  for bad in '"orch"' '"widget-orch"' '"gadget-orch"' '"gadget-lead"' '"root"' '"__proto__"' '"constructor"' '""' '["core"]' '{"core":1}' 'true'; do
    assert_eq "$(_tk_post grant "{\"ws\":\"alpha\",\"product\":\"widget\",\"to\":$bad,\"webdriver\":false,\"activated\":true}")" "400"
    assert_contains "$(jq -r .line "$T/out")" "A talk is with a product's lead, its orchestrator or core"
  done
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"plain","to":"lead"}')" "409"
  assert_contains "$(jq -r .line "$T/out")" "plain has no lead to hand a talk to"
  assert_eq "$(wc -l <"$T/google.log" | tr -d ' ')" "2"
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status" | jq -r .budget.used)" "0.46"
  # core's tools read any product; a product no workspace has is not found
  assert_eq "$(jq -c '[.workspaces[] | [.workspace, ([.products[].name] | join(","))]]' <<<"$(_tk_tool "$id" list_products '{}')")" '[["alpha","widget,gadget,plain"]]'
  assert_eq "$(jq -c '[.product, .items[0].title]' <<<"$(_tk_tool "$id" list_backlog '{}')")" '["widget","Widget sign-in"]'
  assert_eq "$(jq -c '[.product, .items[0].title]' <<<"$(_tk_tool "$id" list_backlog '{"workspace":"alpha","product":"gadget"}')")" '["gadget","Gadget secret plan"]'
  assert_contains "$(jq -r .text <<<"$(_tk_tool "$id" read_page '{"product":"gadget","name":"product/gadget-plan.md"}')")" "Not for widget."
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" read_page '{"product":"gadget","name":"../../widget/pages/plan.md"}')")" "gadget has no page named"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" list_backlog '{"workspace":"beta","product":"widget"}')")" "There is no workspace beta on this box"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" show_item '{"id":"b1","product":"../gadget"}')")" "There is no product ../gadget in alpha"
  # and none that changes anything: no answer, no note, and what he asks for is only collected
  local t r before; before="$(_tk_state)"
  for t in propose_answer confirm_answer send_note draft_item; do
    assert_eq "$(jq -r .error <<<"$(_tk_tool "$id" "$t" '{"to":"lead","text":"x","title":"x","why":"y","id":"1","option":1,"label":"a","token":"t"}')")" "There is no tool called $t."
  done
  r="$(_tk_tool "$id" draft_request '{"title":"Put gadget ahead of widget","why":"the gadget launch comes first","criteria":["gadget-lead ranks the launch first"]}')"
  assert_eq "$(jq -r .drafted <<<"$r")" "1"
  assert_contains "$(jq -r .note <<<"$r")" "Nothing was done"
  assert_eq "$(jq -c '.drafts | map(.title)' "$T/out")" '["Put gadget ahead of widget"]'
  assert_eq "$(_tk_state)" "$before"
  # the lead's talk: none of core's tools, and no other product or workspace
  for t in list_products list_agents draft_request; do
    assert_eq "$(jq -r .error <<<"$(_tk_tool "$lead" "$t" '{"title":"x","why":"y"}')")" "There is no tool called $t."
  done
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$lead" list_backlog '{"workspace":"alpha","product":"gadget"}')")" "gadget is not open to it"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$lead" list_backlog '{"workspace":"beta"}')")" "beta is not open to it"
  assert_eq "$(jq -c '[.product, .items[0].title]' <<<"$(_tk_tool "$lead" list_backlog '{"workspace":"alpha"}')")" '["widget","Widget sign-in"]'
  _tk_down
}

# A talk with core is kept in core's folder for the product and mailed to core
# (the root mailbox) once, with what he asked for and the transcript; the
# product's lead hears nothing. Only core answers it: a person's shell, the
# product's lead and its builder are refused, and a reply file written beside
# the talk without the verb is not shown. Core's answer shows on that talk.
# And core does not answer a talk that was with the lead.
test_talk_to_core_reaches_core_once_and_only_core_answers_it() {
  _tk_boot
  local id out; id="$(_tk_grant_core)"
  _tk_tool "$id" draft_request '{"title":"Put gadget ahead of widget","why":"the gadget launch comes first","criteria":["gadget-lead ranks the launch first"]}' >/dev/null
  local end="{\"session\":\"$id\",\"transcript\":[{\"who\":\"owner\",\"text\":\"Put gadget first.\"},{\"who\":\"model\",\"text\":\"I have noted that for core.\"}]}"
  assert_eq "$(_tk_post end "$end")" "200"
  assert_eq "$(jq -r .to "$T/out")" "core"
  local file; file="$(jq -r .file "$T/out")"
  assert_contains "$file" "$W/.cel/products/widget/core/talks/"
  assert_contains "$(cat "$file")" "with core"
  assert_contains "$(cat "$file")" "1. Put gadget ahead of widget"
  assert_contains "$(cat "$file")" "Owner: Put gadget first."
  # a second end (a retry, another tab) sends nothing more
  assert_eq "$(_tk_post end "$end")" "200"
  local mail; mail="$(jq -c 'select(.to == "root")' "$T/inbox/alpha.jsonl")"
  assert_eq "$(printf '%s\n' "$mail" | grep -c .)" "1"
  assert_eq "$(jq -r .from <<<"$mail")" "talk"
  local msg; msg="$(jq -r .message <<<"$mail")"
  assert_contains "$msg" "TALK $id: the owner talked to core by voice, from widget in alpha"
  assert_contains "$msg" "cel talk reply $id --workspace alpha --product widget --file <answer.md>"
  assert_contains "$msg" "1. Put gadget ahead of widget"
  assert_contains "$msg" "   - gadget-lead ranks the launch first"
  assert_contains "$msg" "Owner: Put gadget first."
  assert_contains "$msg" "Voice: I have noted that for core."
  assert_contains "$msg" "$file"
  assert_eq "$(jq -c 'select(.to == "widget-lead" or .to == "widget-orch")' "$T/inbox/alpha.jsonl")" ""
  # only core answers it
  local session="http://127.0.0.1:$DASH_PORT/api/talk/session?id="
  if out="$( (cd "$W" && "$CEL_ROOT/bin/cel" talk reply "$id" --text "from a shell" --product widget) 2>&1)"; then _tk_fail "a person's shell answered core's talk"; fi
  assert_contains "$out" "talk $id was with core, so only core answers it"
  if out="$(_tk_reply_as lead widget widget-lead "$id" --text "from the lead" --workspace alpha --product widget)"; then _tk_fail "the lead answered core's talk"; fi
  assert_contains "$out" "talk $id was with core, so only core answers it"
  if out="$(_tk_reply_as solo widget widget-orch "$id" --text "from the builder" --workspace alpha --product widget)"; then _tk_fail "the builder answered core's talk"; fi
  assert_contains "$out" "talk $id was with core, so only core answers it"
  assert_eq "$(curl -sf "$session$id" | jq -r .reply)" "null"
  printf '{"talk":"%s","product":"widget","by":"widget-lead","text":"written by hand"}' "$id" > "${file%.md}.reply.json"
  assert_eq "$(curl -sf "$session$id" | jq -r .reply)" "null"
  out="$(_tk_reply_as core '' root "$id" --text "Asked gadget-lead to rank the launch first." --workspace alpha --product widget)" || _tk_fail "core could not answer its own talk: $out"
  assert_eq "$(curl -sf "$session$id" | jq -c '[.to, .reply.text, .reply.by]')" '["core","Asked gadget-lead to rank the launch first.","core"]'
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha" \
    | jq -c --arg a "$id" '.products[] | select(.name == "widget") | .talks[] | select(.id == $a) | [.to, .reply.by]')" '["core","core"]'
  local n; n="$(jq -c 'select(.kind == "decision" and .notice == "talk")' "$T/inbox/alpha.jsonl")"
  assert_eq "$(printf '%s\n' "$n" | grep -c .)" "1"
  assert_eq "$(jq -r .title <<<"$n")" "Talk $id (widget): Asked gadget-lead to rank the launch first."
  # a talk that was with the lead is not core's to answer, and stays the lead seat's
  local l; l="$(_tk_grant)"
  _tk_post end "{\"session\":\"$l\",\"transcript\":[{\"who\":\"owner\",\"text\":\"For the lead.\"}]}" >/dev/null
  assert_eq "$(jq -r .to "$T/out")" "lead"
  if out="$(_tk_reply_as core '' root "$l" --text "from core" --workspace alpha --product widget)"; then _tk_fail "core answered the lead's talk"; fi
  assert_contains "$out" "talk $l was with widget-lead, so only widget's lead seat answers it"
  assert_eq "$(curl -sf "$session$l" | jq -r .reply)" "null"
  out="$(_tk_reply_as lead widget widget-lead "$l" --text "Added b2." --workspace alpha --product widget)" || _tk_fail "the lead could not answer its own talk: $out"
  assert_eq "$(curl -sf "$session$l" | jq -c '[.to, .reply.text, .reply.by]')" '["lead","Added b2.","widget-lead"]'
  # CEL_DASH_SHOTS: the Talk screen with its Talk to choice and core's answer
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then
    local chrome
    chrome="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
    timeout -k 2 60 "$chrome" --headless --no-sandbox --disable-gpu --hide-scrollbars --window-size=1280,1100 --virtual-time-budget=6000 \
      --screenshot="$CEL_DASH_SHOTS/talk-to-core.png" "http://127.0.0.1:$DASH_PORT/talk?ws=alpha" >/dev/null 2>&1 || true
  fi
  _tk_down
}

# One cap for every talk: a talk with the orchestrator or with core is counted
# in the same ledger as a talk with a lead, so any one's spend can close Talk
# for all three.
test_talk_every_choice_counts_toward_the_one_monthly_cap() {
  TK_CONFIG='  monthly_cap_usd: 0.7
' _tk_boot
  _tk_grant >/dev/null
  _tk_grant_orch >/dev/null
  _tk_grant_core >/dev/null
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status" | jq -r .budget.used)" "0.69"
  assert_eq "$(jq -r 'select(.kind == "grant") | .to' "$T/state/talk/spend.jsonl" | tr '\n' ' ')" "lead orchestrator core "
  local reset to; reset="$(date -u -d "$(date -u +%Y-%m-01) +1 month" '+%-d %B %Y')"
  for to in "$TK_OWNER" "$TK_ORCH" "$TK_CORE"; do
    assert_eq "$(_tk_post grant "$to")" "402"
    assert_eq "$(jq -r .line "$T/out")" "Talk is off until $reset: this month's voice spend is USD 0.69 of its USD 0.70 cap, and a talk can cost up to USD 0.23."
  done
  assert_eq "$(wc -l <"$T/google.log" | tr -d ' ')" "3"
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status" | jq -r .budget.used)" "0.69"
  _tk_down
}

# A grant for a product's orchestrator is locked to that orchestrator's prompt
# and tools: its product's backlog, pages, pull requests with their review and
# CI, what is in flight and the owner's cards about the product - and nothing
# that answers, sends or otherwise changes anything. It reads no other
# product or workspace and has none of core's tools. A product with no lead
# still has its orchestrator.
test_talk_to_orchestrator_is_locked_to_its_products_read_only_tools() {
  _tk_boot
  assert_eq "$(_tk_post grant "$TK_ORCH")" "200"
  assert_eq "$(jq -r .to "$T/out")" "orchestrator"
  local id; id="$(jq -r .session "$T/out")"
  local g s='.body.bidiGenerateContentSetup'
  g="$(sed -n 1p "$T/google.log")"
  assert_eq "$(jq -r "[$s.tools[0].functionDeclarations[].name] | join(\" \")" <<<"$g")" "$TK_ORCH_TOOLS"
  local sys; sys="$(jq -r "$s.systemInstruction.parts[0].text" <<<"$g")"
  assert_contains "$sys" "You are the voice of widget-orch"
  assert_contains "$sys" "You only read."
  _tk_absent "$sys" "the lead of the product"
  _tk_absent "$sys" "the voice of core"
  # its own product, read
  assert_eq "$(jq -c '[.product, .items[0].title]' <<<"$(_tk_tool "$id" list_backlog '{}')")" '["widget","Widget sign-in"]'
  assert_eq "$(jq -r .title <<<"$(_tk_tool "$id" show_item '{"id":"b1"}')")" "Widget sign-in"
  assert_eq "$(jq -c .pages <<<"$(_tk_tool "$id" list_pages '{}')")" '["product/plan.md"]'
  assert_eq "$(jq -c '[.product, (.prs | length)]' <<<"$(_tk_tool "$id" list_open_prs '{}')")" '["widget",0]'
  assert_contains "$(jq -r .read <<<"$(_tk_tool "$id" in_flight '{}')")" "Nothing in widget is building or built now."
  assert_eq "$(jq -c '.decisions' <<<"$(_tk_tool "$id" list_decisions '{}')")" '[]'
  # no other product or workspace, and none of core's tools
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" list_backlog '{"product":"gadget"}')")" "This talk is about widget; gadget is not open to it"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" list_backlog '{"workspace":"beta"}')")" "beta is not open to it"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" read_page '{"name":"product/gadget-plan.md"}')")" "widget has no page named"
  # nothing that changes anything: no answer, no note, and what he asks for is only collected
  local t r before; before="$(_tk_state)"
  for t in list_products list_agents propose_answer confirm_answer send_note draft_item; do
    assert_eq "$(jq -r .error <<<"$(_tk_tool "$id" "$t" '{"to":"lead","text":"x","title":"x","why":"y","id":"1","option":1,"label":"a","token":"t"}')")" "There is no tool called $t."
  done
  r="$(_tk_tool "$id" draft_request '{"title":"Rebase the sign-in PR","why":"it is behind main","criteria":["its checks are green"]}')"
  assert_eq "$(jq -r .drafted <<<"$r")" "1"
  assert_contains "$(jq -r .note <<<"$r")" "Nothing was done"
  assert_contains "$(jq -r .error <<<"$(_tk_tool "$id" draft_request '{"title":"x","why":"y","product":"gadget"}')")" "gadget is not open to it"
  assert_eq "$(_tk_state)" "$before"
  # a product with no lead has its orchestrator
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"plain","to":"orchestrator"}')" "200"
  assert_contains "$(jq -r "$s.systemInstruction.parts[0].text" <<<"$(sed -n 2p "$T/google.log")")" "You are the voice of plain-orch"
  _tk_down
}

# A talk with a product's orchestrator is kept in that orchestrator's folder
# for the product and mailed to <product>-orch once; no other product's
# orchestrator, no lead and not core hear of it. Only that orchestrator
# answers it: a person's shell, the lead, core, another product's
# orchestrator and one of the product's own lanes are refused, and a reply
# file written beside the talk without the verb is not shown. Its answer
# shows on that talk. And it answers no talk that was with the lead or core.
test_talk_to_orchestrator_reaches_it_once_and_only_it_answers() {
  _tk_boot
  local id out; id="$(_tk_grant_orch)"
  _tk_tool "$id" draft_request '{"title":"Rebase the sign-in PR","why":"it is behind main","criteria":["its checks are green"]}' >/dev/null
  local end="{\"session\":\"$id\",\"transcript\":[{\"who\":\"owner\",\"text\":\"Rebase the sign-in PR.\"},{\"who\":\"model\",\"text\":\"I have noted that for the orchestrator.\"}]}"
  assert_eq "$(_tk_post end "$end")" "200"
  assert_eq "$(jq -r .to "$T/out")" "orchestrator"
  local file; file="$(jq -r .file "$T/out")"
  assert_contains "$file" "$W/.cel/products/widget/orchestrator/talks/"
  assert_contains "$(cat "$file")" "with widget-orch"
  assert_contains "$(cat "$file")" "1. Rebase the sign-in PR"
  assert_contains "$(cat "$file")" "Owner: Rebase the sign-in PR."
  # a second end (a retry, another tab) sends nothing more
  assert_eq "$(_tk_post end "$end")" "200"
  local mail; mail="$(jq -c 'select(.to == "widget-orch")' "$T/inbox/alpha.jsonl")"
  assert_eq "$(printf '%s\n' "$mail" | grep -c .)" "1"
  assert_eq "$(jq -r .from <<<"$mail")" "talk"
  local msg; msg="$(jq -r .message <<<"$mail")"
  assert_contains "$msg" "TALK $id: the owner talked to you about widget by voice"
  assert_contains "$msg" "cel talk reply $id --file <answer.md>"
  assert_contains "$msg" "1. Rebase the sign-in PR"
  assert_contains "$msg" "   - its checks are green"
  assert_contains "$msg" "Owner: Rebase the sign-in PR."
  assert_contains "$msg" "Voice: I have noted that for the orchestrator."
  assert_contains "$msg" "$file"
  assert_eq "$(jq -c 'select(.to == "gadget-orch" or .to == "plain-orch" or .to == "widget-lead" or .to == "root")' "$T/inbox/alpha.jsonl")" ""
  # only widget-orch answers it
  local session="http://127.0.0.1:$DASH_PORT/api/talk/session?id="
  if out="$( (cd "$W" && "$CEL_ROOT/bin/cel" talk reply "$id" --text "from a shell" --product widget) 2>&1)"; then _tk_fail "a person's shell answered the orchestrator's talk"; fi
  assert_contains "$out" "talk $id was with widget-orch, so only widget-orch answers it"
  if out="$(_tk_reply_as lead widget widget-lead "$id" --text "from the lead" --workspace alpha --product widget)"; then _tk_fail "the lead answered the orchestrator's talk"; fi
  assert_contains "$out" "talk $id was with widget-orch, so only widget-orch answers it"
  if out="$(_tk_reply_as core '' root "$id" --text "from core" --workspace alpha --product widget)"; then _tk_fail "core answered the orchestrator's talk"; fi
  assert_contains "$out" "talk $id was with widget-orch, so only widget-orch answers it"
  if out="$(TK_CWD="$W" _tk_reply_as solo gadget gadget-orch "$id" --text "from gadget's orchestrator" --product widget)"; then _tk_fail "another product's orchestrator answered it"; fi
  assert_contains "$out" "this agent belongs to product 'gadget', not 'widget'"
  if out="$(TK_CWD="$W" _tk_reply_as solo gadget gadget-orch "$id" --text "from gadget's orchestrator")"; then _tk_fail "another product's orchestrator answered it as its own"; fi
  assert_contains "$out" "gadget has no talk $id"
  if out="$(TK_CWD="$W" _tk_reply_as solo widget widget-lane-ui "$id" --text "from a lane")"; then _tk_fail "a lane answered the orchestrator's talk"; fi
  assert_contains "$out" "talk $id was with widget-orch, so only widget-orch answers it - this agent is widget-lane-ui"
  assert_eq "$(curl -sf "$session$id" | jq -r .reply)" "null"
  printf '{"talk":"%s","product":"widget","by":"widget-lead","text":"written by hand"}' "$id" > "${file%.md}.reply.json"
  assert_eq "$(curl -sf "$session$id" | jq -r .reply)" "null"
  # its own answer, by the line its TALK message gave, shows beside its talk
  out="$(TK_CWD="$W" _tk_reply_as solo widget widget-orch "$id" --text "Rebased widget#5; its checks are green.")" || _tk_fail "the orchestrator could not answer its own talk: $out"
  assert_eq "$(curl -sf "$session$id" | jq -c '[.to, .reply.text, .reply.by]')" '["orchestrator","Rebased widget#5; its checks are green.","widget-orch"]'
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha" \
    | jq -c --arg a "$id" '.products[] | select(.name == "widget") | .talks[] | select(.id == $a) | [.to, .reply.by]')" '["orchestrator","widget-orch"]'
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha" | jq -c '.products[] | select(.name == "gadget") | .talks')" "[]"
  local n; n="$(jq -c 'select(.kind == "decision" and .notice == "talk")' "$T/inbox/alpha.jsonl")"
  assert_eq "$(printf '%s\n' "$n" | grep -c .)" "1"
  assert_eq "$(jq -r .title <<<"$n")" "Talk $id (widget): Rebased widget#5; its checks are green."
  # a talk that was with the lead, or with core, is not the orchestrator's to answer
  local l c; l="$(_tk_grant)"
  _tk_post end "{\"session\":\"$l\",\"transcript\":[{\"who\":\"owner\",\"text\":\"For the lead.\"}]}" >/dev/null
  if out="$(TK_CWD="$W" _tk_reply_as solo widget widget-orch "$l" --text "from the orchestrator")"; then _tk_fail "the orchestrator answered the lead's talk"; fi
  assert_contains "$out" "talk $l was with widget-lead, so only widget's lead seat answers it"
  assert_eq "$(curl -sf "$session$l" | jq -r .reply)" "null"
  c="$(_tk_grant_core)"
  _tk_post end "{\"session\":\"$c\",\"transcript\":[{\"who\":\"owner\",\"text\":\"For core.\"}]}" >/dev/null
  if out="$(TK_CWD="$W" _tk_reply_as solo widget widget-orch "$c" --text "from the orchestrator")"; then _tk_fail "the orchestrator answered core's talk"; fi
  assert_contains "$out" "talk $c was with core, so only core answers it"
  assert_eq "$(curl -sf "$session$c" | jq -r .reply)" "null"
  # CEL_DASH_SHOTS: the Talk screen with its three Talk to choices and the orchestrator's answer
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then
    local chrome
    chrome="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
    timeout -k 2 60 "$chrome" --headless --no-sandbox --disable-gpu --hide-scrollbars --window-size=1280,1100 --virtual-time-budget=6000 \
      --screenshot="$CEL_DASH_SHOTS/talk-to-orchestrator.png" "http://127.0.0.1:$DASH_PORT/talk?ws=alpha" >/dev/null 2>&1 || true
  fi
  _tk_down
}
