# shellcheck shell=bash
# The dashboard app (tools/dash/app): the factory screens on UI SDK, served by
# the real dash server from its committed build at /, each screen's path and
# the classic page at /classic. The browser test answers every /api/ call
# from tests/fixtures/dash-v2 (tests/lib/dash-app-browser.mjs), so nothing
# here reads a real inbox, decision or agent.
source "$CEL_ROOT/lib/common.sh"

_da_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'; }

_da_boot() {
  DA_CHROME="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/inbox" "$T/home" "$T/shots" "$T/update"
  printf '#!/usr/bin/env bash\nprintf "{\\"result\\":{\\"agents\\":[]}}"\n' > "$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$T/bin/gh"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$T/bin/cel"
  chmod +x "$T/bin/herdr" "$T/bin/gh" "$T/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  printf 'main+3 abc1234\n' > "$T/update/available"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_UPDATE_DIR="$T/update"
  DASH_PORT="$(_da_port)"
  CEL_DASH_CONFIG="{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":$DASH_PORT,\"repos\":[],\"services\":[],\"build\":\"v9.9.9 abc1234\"}" \
    CEL_DASH_CEL="$T/bin/cel" PATH="$T/bin:$PATH" node "$CEL_ROOT/tools/dash/server.mjs" >"$T/dash.log" 2>&1 &
  DASH_PID=$!
  trap '_da_down' EXIT
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
}
_da_down() {
  if [ -n "${DASH_PID:-}" ]; then kill "$DASH_PID" 2>/dev/null || true; wait "$DASH_PID" 2>/dev/null || true; fi
  DASH_PID=""; if [ -n "${T:-}" ]; then rm -rf "$T"; fi; T=""; trap - EXIT
}
_da_get() { curl -s -m 20 -o "$T/body" -D "$T/head" -w '%{http_code}' "http://127.0.0.1:$DASH_PORT$1"; }

test_dash_app_is_the_front_door_every_screen_loads_it_and_classic_stays() {
  _da_boot
  local p asset
  for p in / '/?ws=alpha' /pipelines /runs /decisions '/decisions?ws=alpha' /risk; do
    assert_eq "$(_da_get "$p")" "200"
    assert_contains "$(cat "$T/body")" 'id="root"'
    assert_contains "$(tr -d '\r' < "$T/head")" "cache-control: no-store, must-revalidate"
  done
  # the build line and the steward's update note are spliced in, never the placeholders
  assert_contains "$(cat "$T/body")" 'content="v9.9.9 abc1234"'
  assert_contains "$(cat "$T/body")" 'content="main +3: run cel update"'
  if grep -q '__CEL_' "$T/body"; then echo "placeholder left in the app index"; _da_down; return 1; fi
  # the browser's control token, the same one the classic page carries
  assert_contains "$(cat "$T/body")" "<meta name=\"cel-csrf-token\" content=\"$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)\">"
  # its hashed assets are served for good; nothing else under /assets is
  asset="$(grep -o '/assets/index-[A-Za-z0-9_-]*\.js' "$T/body" | head -1)"
  [ -n "$asset" ] || { echo "no app script in the index"; _da_down; return 1; }
  assert_eq "$(_da_get "$asset")" "200"
  assert_contains "$(tr -d '\r' < "$T/head")" "content-type: text/javascript"
  assert_contains "$(tr -d '\r' < "$T/head")" "cache-control: public, max-age=31536000, immutable"
  assert_eq "$(_da_get /assets/missing-abc.js)" "404"
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' --path-as-is "http://127.0.0.1:$DASH_PORT/assets/../server.mjs")" "404"
  assert_eq "$(_da_get /app/dist/index.html)" "404"
  assert_eq "$(_da_get /nope)" "404"
  # the classic page, kept for one release, with its token and its scripts
  assert_eq "$(_da_get /classic)" "200"
  assert_contains "$(cat "$T/body")" 'src="/v2.js"'
  assert_contains "$(cat "$T/body")" 'main +3'
  if grep -q '__CEL_CSRF__' "$T/body"; then echo "csrf placeholder left in the classic page"; _da_down; return 1; fi
  assert_eq "$(_da_get '/classic?ws=alpha')" "200"
  _da_down
}

# The committed build is the one the sources make: a box serves app/dist as it
# pulled it, so a source change without its build would never reach anyone
# (CI rebuilds it and compares).
test_dash_app_build_is_committed_with_its_pins() {
  local d="$CEL_ROOT/tools/dash/app" f
  [ -f "$d/dist/index.html" ] || { echo "tools/dash/app/dist/index.html is missing - run npm run build in tools/dash/app"; return 1; }
  for f in $(grep -o '/assets/[A-Za-z0-9_.-]*' "$d/dist/index.html"); do
    [ -f "$d/dist$f" ] || { echo "the index names $f but dist has no such file"; return 1; }
  done
  assert_eq "$(jq -r '.dependencies["@ui-sdk/core"] + " " + .dependencies["@ui-sdk/react"]' "$d/package.json")" "0.1.0-beta.24 0.1.0-beta.24"
  assert_eq "$(jq -r '.packages["node_modules/@ui-sdk/react"].version' "$d/package-lock.json")" "0.1.0-beta.24"
}

# Keyboard and focus in a real browser: every control is reached by Tab, the
# workspace list and the screens move with arrow keys, a screen change lands
# focus on its heading, and the page draws in both color schemes.
test_dash_app_keyboard_walk_and_both_schemes_in_a_real_browser() {
  _da_boot
  local out
  out="$(CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-browser.mjs" \
    "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" "$T/shots")"
  if printf '%s' "$out" | jq -e .skip >/dev/null 2>&1; then
    echo "SKIP: $(printf '%s' "$out" | jq -r .skip) - set CEL_TEST_CHROME" >&2
    _da_down
    [ -z "${CI:-}" ] && return 2
    return 1
  fi
  echo "app: $out" >&2
  j() { printf '%s' "$out" | jq -r "$@"; }
  assert_eq "$(j .loaded)" "true"
  assert_eq "$(j -c .errors)" "[]"
  assert_eq "$(j .title)" "Celestial"
  assert_eq "$(j -c .products)" '["widget","gadget"]'
  assert_contains "$(j .summary)" "Needs you 3 1 urgent, across 2 workspaces"
  assert_contains "$(j .summary)" "Open PRs 2 1 approved, 1 with changes requested, 1 conflicting"
  assert_eq "$(j .current)" "Factory"
  assert_eq "$(j .decisionsDescribed)" "3 decisions need you"
  [ "$(j .light)" != "$(j .dark)" ] || { echo "dark scheme painted the light background"; _da_down; return 1; }
  assert_eq "$(j -c .listbox)" '["All workspaces","alpha","bundle"]'
  assert_eq "$(j -c .walk)" "$(jq -nc '[
    "Tab -> a Skip to content @ /",
    "Tab -> combobox Workspace @ /",
    "Enter -> option All workspaces @ /",
    "Enter -> combobox Workspace @ /?ws=alpha",
    "Tab -> a Classic dashboard @ /?ws=alpha",
    "Tab -> a Factory @ /?ws=alpha",
    "ArrowDown -> a Pipelines @ /?ws=alpha",
    "ArrowDown -> a Runs @ /?ws=alpha",
    "ArrowDown -> a Decisions @ /?ws=alpha",
    "Enter -> h1 Decisions @ /decisions?ws=alpha",
    "Shift+Tab -> a Risk checkpoint @ /decisions?ws=alpha",
    "Home -> a Factory @ /decisions?ws=alpha",
    "Enter -> h1 Factory @ /?ws=alpha",
    "Tab -> a See what needs you @ /?ws=alpha",
    "Tab -> radio All agents @ /?ws=alpha",
    "ArrowRight -> radio Long-lived @ /?ws=alpha"
  ]')"
  assert_eq "$(j -c .longLived)" '["widget-orch","widget-docs"]'
  # the decisions screen: the waiting list in answering order, the card with
  # its recommendation checked, j to move, Enter into the choice, the board
  assert_eq "$(j .decisions.loaded)" "true"
  assert_eq "$(j -c .decisions.entries)" '["widget#31: migration renames a column","gadget run 58: device QA image is missing the Android 15 emulator","gadget: react-native 0.80 upgrade","widget-web run 139: scope grew past the ask"]'
  assert_eq "$(j .decisions.card)" "widget#31: migration renames a column"
  assert_eq "$(j .decisions.position)" "1 of 4"
  assert_eq "$(j .decisions.checked)" "Split it into add, backfill, then drop recommended"
  assert_eq "$(j .decisions.routine)" "3 routine notices hidden: 1 landed, 1 rebased, 1 restart"
  assert_eq "$(j .decisions.afterJ)" "gadget run 58: device QA image is missing the Android 15 emulator"
  assert_contains "$(j .decisions.enter)" "radio Split it into add, backfill, then drop"
  assert_eq "$(j -c .decisions.columns)" '["Urgent2: widget#31: migration renames a column | gadget run 58: device QA image is missing the Android 15 emulator","Blocks work1: gadget: react-native 0.80 upgrade","Can wait1: widget-web run 139: scope grew past the ask"]'
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then cp "$T"/shots/app-*.png "$CEL_DASH_SHOTS"/ 2>/dev/null || true; fi
  assert_eq "$(j .room)" "/classic?ws=alpha#room=alpha-orch"
  assert_eq "$(j .roomFresh)" "/classic#room=bundle-orch"
  _da_down
}
