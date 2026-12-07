# shellcheck shell=bash
# Talk (docs/talk.md): a voice talk with a product's lead from the dashboard.
# The real server, the real `cel backlog` and `cel inbox`, and a stand-in for
# Google's token endpoint that records what it was asked.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)

TK_KEY="AIzaTEST-key-never-shown-0123456789"

_tk_absent() { case "$1" in *"$2"*) printf 'found what must not be there: [%s]\n' "$2" >&2; return 1 ;; esac; }
_tk_fail() { printf '%s\n' "$1" >&2; return 1; }
_tk_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'; }

# Google's POST /v1beta/auth_tokens: each request is one line in google.log;
# google.mode "deny" answers 403 as Google does for a bad key.
_tk_google() {
  cat >"$T/google.mjs" <<'JS'
import { createServer } from 'node:http';
import { appendFileSync, readFileSync } from 'node:fs';
const [log, modeFile] = process.argv.slice(2);
const srv = createServer(async (req, res) => {
  let body = '';
  for await (const c of req) body += c;
  appendFileSync(log, JSON.stringify({ path: req.url, key: req.headers['x-goog-api-key'] || null, body: JSON.parse(body || '{}') }) + '\n');
  let mode = 'ok';
  try { mode = readFileSync(modeFile, 'utf8').trim(); } catch {}
  if (mode === 'deny') { res.writeHead(403, { 'content-type': 'application/json' }).end('{"error":{"code":403,"message":"Method doesn\'t allow unregistered callers (callers without established identity). Please use API Key."}}'); return; }
  res.writeHead(200, { 'content-type': 'application/json' }).end('{"name":"auth_tokens/stand-in-token"}');
});
srv.listen(0, '127.0.0.1', () => console.log(`port ${srv.address().port}`));
JS
  node "$T/google.mjs" "$T/google.log" "$T/google.mode" >"$T/google.out" 2>&1 &
  TK_GOOGLE_PID=$!
  local i; for i in $(seq 1 50); do grep -q '^port ' "$T/google.out" 2>/dev/null && break; sleep 0.1; done
  TK_GOOGLE="http://127.0.0.1:$(sed -n 's/^port //p' "$T/google.out")"
}

# Workspace alpha builds two products with leads, widget and gadget, each
# with a backlog item and a page of its own. TK_NO_KEY=1 starts the server
# with no Google key; TK_CONFIG is the box config's talk: section.
_tk_boot() {
  T="$(mktemp -d)"
  W="$T/alpha"
  mkdir -p "$T/bin" "$T/inbox" "$T/home" "$T/state" "$W/.cel/products/widget/pages" "$W/.cel/products/gadget/pages"
  printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[],\"workspaces\":[],\"panes\":[]}}'" > "$T/bin/herdr"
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
  trap '_tk_down' EXIT
  if [ "${TK_NO_KEY:-0}" = 1 ]; then unset GEMINI_API_KEY; else export GEMINI_API_KEY="$TK_KEY"; fi
  export CEL_TALK_GEMINI_BASE="$TK_GOOGLE" CEL_CONFIG_FILE="$T/config.yaml" CEL_DASH_STATE_DIR="$T/state"
  _dash_launch _tk_port "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$W\",\"host\":\"127.0.0.1\",\"port\":@PORT@,\"repos\":[],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  unset GEMINI_API_KEY CEL_TALK_GEMINI_BASE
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
_tk_post() { # <name> <json> [extra curl args...]
  local n="$1" b="$2"; shift 2
  local browser=(-H 'sec-fetch-site: same-origin' -H 'sec-fetch-mode: cors' -A 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0 Safari/537.36')
  [ "${TK_SCRIPT:-0}" = 0 ] || browser=()
  curl -s -m 30 -o "$T/out" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" "${browser[@]}" "$@" \
    -d "$b" "http://127.0.0.1:$DASH_PORT/api/talk/$n"
}
_tk_grant() { _tk_post grant '{"ws":"alpha","product":"widget"}' >/dev/null; jq -r .session "$T/out"; }

# Only the owner's own browser on the dashboard reaches the lead. A script,
# curl, a headless browser or a talk asked for as a test is a TEST talk: its
# transcript says so and stays in the dashboard's state, and no lead hears of it.
test_talk_a_scripted_or_test_session_reaches_no_lead() {
  _tk_boot
  local id kind body end='{"who":"owner","text":"Please add export to CSV."}'
  for kind in script flag headless; do
    body='{"ws":"alpha","product":"widget"}'
    case "$kind" in
      script) id="$(TK_SCRIPT=1 _tk_grant)" ;;
      flag) _tk_post grant '{"ws":"alpha","product":"widget","test":true}' >/dev/null; id="$(jq -r .session "$T/out")" ;;
      headless) _tk_post grant "$body" -A 'Mozilla/5.0 (X11; Linux x86_64) HeadlessChrome/150.0' >/dev/null; id="$(jq -r .session "$T/out")" ;;
    esac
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
    "list_backlog show_item list_pages read_page list_open_prs draft_item"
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
      "$chrome" --headless --no-sandbox --disable-gpu --hide-scrollbars --window-size=1280,900 --virtual-time-budget=6000 \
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
  # an ended talk is settled on the server's clock: one minute used, nine back
  _tk_post end "{\"session\":\"$a\",\"transcript\":[]}" >/dev/null
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/talk/status" | jq -r .budget.used)" "0.253"
  assert_eq "$(_tk_post grant '{"ws":"alpha","product":"widget"}')" "200"
  : "$b"
  _tk_down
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
  name: 'fake', label: 'Fake voice', configured: () => true, missingLine: 'no fake key', usdPerMinute: 0.01, rateSource: 'a test',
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
const g = await call('POST', '/api/talk/grant', { ws: 'alpha', product: 'widget' });
const t = await call('POST', '/api/talk/tool', { session: g.body.session, calls: [{ id: 'c', name: 'draft_item', args: { title: 'A', why: 'B' } }] });
const e = await call('POST', '/api/talk/end', { session: g.body.session, transcript: [{ who: 'owner', text: 'hi' }], close: { code: 4000 } });
console.log(JSON.stringify({ grant: g.code, provider: g.body.provider, url: g.body.connect.url, usd: g.body.budget.session_usd, tools: granted[0].cfg.tools.map((x) => x.name).length,
  drafted: t.body.responses[0].response.drafted, end: e.code, line: e.body.line, mailed: ran.filter((r) => r.startsWith('cel inbox')).length }));
JS
  local out; out="$(node "$T/fake.mjs")"
  rm -rf "$T"
  assert_eq "$out" '{"grant":200,"provider":"fake","url":"fake://voice","usd":0.1,"tools":6,"drafted":1,"end":200,"line":"fake says no","mailed":1}'
}
