# shellcheck shell=bash
# The dashboard app (tools/dash/app): the factory screens on UI SDK, served by
# the real dash server from its committed build at /, each screen's path and
# the classic page at /classic. The browser test answers every /api/ call
# from tests/fixtures/dash-v2 (tests/lib/dash-app-browser.mjs), so nothing
# here reads a real inbox, decision or agent.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/checkpoint-card.sh"

_da_boot() {
  DA_CHROME="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  DA_NODE="$(node -p process.execPath)"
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
  trap '_da_down' EXIT
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[],\"build\":\"v9.9.9 abc1234\"}" \
    "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
}
_da_down() {
  _dash_stop_group "${DASH_PID:-}"
  DASH_PID=""; if [ -n "${T:-}" ]; then rm -rf "$T"; fi; T=""; trap - EXIT
}
_da_get() { curl -s -m 20 -o "$T/body" -D "$T/head" -w '%{http_code}' "http://127.0.0.1:$DASH_PORT$1"; }

test_dash_app_is_the_front_door_every_screen_loads_it_and_classic_stays() {
  _da_boot
  local p asset
  for p in / '/?ws=alpha' /pipelines /runs /inbox '/inbox?ws=alpha' /decisions '/decisions?ws=alpha' /backlog /pulls '/pulls?ws=alpha' '/pr?pr=alpha%2Fwidget%238' /risk /accounts /skills /settings /agents /talk '/product?product=alpha%2Fwidget' /product/alpha/widget /product/widget; do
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
  # the open PRs as cards answer JSON for a workspace; a visual token that names no file of the feed is refused, never read
  assert_eq "$(_da_get '/api/v2/pulls?ws=alpha')" "200"
  assert_contains "$(cat "$T/body")" '"prs"'
  assert_eq "$(_da_get '/api/v2/pr-media?src=bogus')" "400"
  # the classic page, kept for one release, with its token and its scripts
  assert_eq "$(_da_get /classic)" "200"
  assert_contains "$(cat "$T/body")" 'src="/v2.js"'
  assert_contains "$(cat "$T/body")" 'main +3'
  if grep -q '__CEL_CSRF__' "$T/body"; then echo "csrf placeholder left in the classic page"; _da_down; return 1; fi
  assert_eq "$(_da_get '/classic?ws=alpha')" "200"
  # and the script it loads is served, so the page works, not just its shell
  assert_eq "$(_da_get /v2.js)" "200"
  assert_contains "$(tr -d '\r' < "$T/head")" "content-type: text/javascript"
  _da_down
}

# THE FULL VIEW PASS (dash-app-contrast.mjs over all 30 views, both schemes), in two halves: one node run each, merged into
# one output. A whole pass runs past the suite's per-test wall limit under load, and every view is still measured.
_da_contrast_pass() { # <out> [VAR=value ...] - the extra variables go to both runs
  local out="$1" a b; shift
  a="home,settings,decisions,decisions-notices,decisions-defer,backlog,pulls,pulls-merged,pr,backlog-detail,risk,risk-detail,runs,run,palette,product,give-open,land-all,pipeline,pipeline-yaml,pipeline-canvas"
  b="product-backlog,product-runs,product-pulls,product-settings,accounts,accounts-apply,hosts,settings-screen,settings-edited,settings-all,skills,skills-open,skills-open-1365,skills-open-1512,skills-open-1920,skills-add,talk,talk-open"
  env "$@" CONTRAST_ONLY="$a" CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$out.1" || return 1
  env "$@" CONTRAST_ONLY="$b" CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$out.2" || return 1
  jq -s '{views: (map(.views) | add), errors: (map(.errors) | add)}' "$out.1" "$out.2" > "$out"
}
# Every screen, and each with its board, drawer, run or tab open, in light and
# dark, as painted in a real browser: text 4.5:1, control edges, focus
# indicators, state fills and graphics 3:1 (tests/lib/dash-contrast.mjs).
test_dash_app_every_screen_passes_contrast_in_light_and_dark() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  _da_contrast_pass "$T/c.json"
  assert_eq "$(jq -c .errors "$T/c.json")" "[]" || { head -c 600 "$T/c.json"; _da_down; return 1; }
  local v s got
  for v in home settings decisions decisions-notices decisions-defer backlog pulls pulls-merged backlog-detail risk risk-detail runs run palette product product-backlog product-runs product-pulls product-settings give-open land-all pipeline pipeline-yaml pipeline-canvas accounts accounts-apply hosts settings-screen settings-edited settings-all skills skills-open skills-open-1365 skills-open-1512 skills-open-1920 skills-add talk talk-open; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, unseen: (.unseen | length), counts: [.text.n, .focus.n], fails: ([.text, .edges, .focus, .states, .graphics] | map(.fails // []) | add)}' "$T/c.json")"
      [ -n "$got" ] || { echo "$v $s never measured"; _da_down; return 1; }
      assert_eq "$(jq -c '{error, unseen, fails}' <<<"$got")" '{"error":null,"unseen":0,"fails":[]}' || { echo "$v $s unseen: $(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s) | .unseen' "$T/c.json")"; _da_down; return 1; }
      [ "$(jq '.counts | all(. > 0)' <<<"$got")" = true ] || { echo "$v $s measured nothing: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# The Agents screen and one agent's detail, and the product's Agents tab, in light and dark: the same measure as the
# full pass, on its own so its views stay inside the suite's wall limit.
test_dash_app_agents_screens_pass_contrast_in_light_and_dark() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  CONTRAST_ONLY=agents,agents-detail,product-agents CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/g.json"
  assert_eq "$(jq -c .errors "$T/g.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in agents agents-detail product-agents; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, unseen: (.unseen | length), counts: [.text.n, .focus.n], fails: ([.text, .edges, .focus, .states, .graphics] | map(.fails // []) | add)}' "$T/g.json")"
      [ -n "$got" ] || { echo "$v $s never measured"; _da_down; return 1; }
      assert_eq "$(jq -c '{error, unseen, fails}' <<<"$got")" '{"error":null,"unseen":0,"fails":[]}' || { echo "$v $s: $(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s) | .fails' "$T/g.json")"; _da_down; return 1; }
      [ "$(jq '.counts | all(. > 0)' <<<"$got")" = true ] || { echo "$v $s measured nothing: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# The Bots page under Settings > Agents & models, and one bot's detail, in light and dark: the same measure as the full
# pass, on its own so its views stay inside the suite's wall limit. The measure reads focus in keyboard mode too.
test_dash_app_bots_screens_pass_contrast_in_light_and_dark() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  CONTRAST_ONLY=bots,bots-detail CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/b.json"
  assert_eq "$(jq -c .errors "$T/b.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in bots bots-detail; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, unseen: (.unseen | length), counts: [.text.n, .focus.n], fails: ([.text, .edges, .focus, .states, .graphics] | map(.fails // []) | add)}' "$T/b.json")"
      [ -n "$got" ] || { echo "$v $s never measured"; _da_down; return 1; }
      assert_eq "$(jq -c '{error, unseen, fails}' <<<"$got")" '{"error":null,"unseen":0,"fails":[]}' || { echo "$v $s: $(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s) | .fails' "$T/b.json")"; _da_down; return 1; }
      [ "$(jq '.counts | all(. > 0)' <<<"$got")" = true ] || { echo "$v $s measured nothing: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# A key that never reaches the page leaves no script focus in keyboard-focus mode, and each focus read
# would then fail for that reason alone. The walk presses Tab again until a script focus in the view
# matches :focus-visible, so the focus reads that follow are the keyboard user's, with no false failures.
# How many presses that takes depends on where the view's focus starts, so the test asserts that the
# walk pressed past the dropped key, not how many presses it took.
test_dash_app_contrast_presses_tab_again_when_its_first_key_is_lost() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  CONTRAST_ONLY=risk,risk-detail CONTRAST_DROP_KEYS=1 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/k.json"
  assert_eq "$(jq -c .errors "$T/k.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in risk risk-detail; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, pressedPastDrop: (.keyboard > 1), focusFails: ((.focus.fails // []) | length), measured: ((.focus.n // 0) > 0)}' "$T/k.json")"
      assert_eq "$got" '{"error":null,"pressedPastDrop":true,"focusFails":0,"measured":true}' || { echo "$v $s: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# Two keys lost in a row: the walk presses past both and still reads the focus as the keyboard user's.
test_dash_app_contrast_recovers_after_two_lost_keys() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  CONTRAST_ONLY=risk,risk-detail CONTRAST_DROP_KEYS=2 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/k.json"
  assert_eq "$(jq -c .errors "$T/k.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in risk risk-detail; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, pressedPastDrops: (.keyboard > 2), focusFails: ((.focus.fails // []) | length), measured: ((.focus.n // 0) > 0)}' "$T/k.json")"
      assert_eq "$got" '{"error":null,"pressedPastDrops":true,"focusFails":0,"measured":true}' || { echo "$v $s: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# With no key reaching the page, every view of the walk is either refused (keyboard mode not set) or
# measured in keyboard mode with no focus failures. Run over every view, so a screen whose probe is a
# text field, or any other control, cannot report focus failures that are the page's modality.
test_dash_app_contrast_with_no_key_never_reports_false_focus_failures() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  _da_contrast_pass "$T/n.json" CONTRAST_DROP_KEYS=3
  assert_eq "$(jq -c .errors "$T/n.json")" "[]" || { _da_down; return 1; }
  local bad
  bad="$(jq -c '[.views[] | select(.error != "keyboard mode not set")
    | select((.error != null) or ((.focus.n // 0) == 0) or (((.focus.fails // []) | length) > 0)) | "\(.view) \(.scheme)"]' "$T/n.json")"
  assert_eq "$(jq -c '(.views | length) > 0' "$T/n.json")" "true" || { _da_down; return 1; }
  assert_eq "$bad" "[]" || { echo "views that are neither refused nor clean: $bad"; _da_down; return 1; }
  _da_down
}

# When no key reaches the page through three presses, the walk refuses each view with
# "keyboard mode not set": it never reports those focus reads as focus failures.
test_dash_app_contrast_refuses_a_view_that_never_gets_keyboard_mode() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  CONTRAST_ONLY=risk,risk-detail CONTRAST_DROP_KEYS=3 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/k.json"
  assert_eq "$(jq -c .errors "$T/k.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in risk risk-detail; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, focusFails: ((.focus.fails // []) | length), measured: (.focus != null)}' "$T/k.json")"
      assert_eq "$got" '{"error":"keyboard mode not set","focusFails":0,"measured":false}' || { echo "$v $s: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# The Skills list and its open skill's pane at 1365x768, scrolled: the pane has its own
# opaque surface and sits beside the list, never over it. The harness reads both boxes in
# a real browser; jsdom has no layout to measure.
test_dash_app_skills_pane_never_covers_the_list_at_1365x768() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  CONTRAST_ONLY=skills-open-1365 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/l.json"
  assert_eq "$(jq -c .errors "$T/l.json")" "[]" || { _da_down; return 1; }
  local s got
  for s in light dark; do
    got="$(jq -c --arg s "$s" '.views[] | select(.view == "skills-open-1365" and .scheme == $s)
      | {error, viewport: .layout.viewport, overlap: .layout.overlap, listOverflowX: .layout.listOverflowX, paneOpaque: (.layout.paneBackground != "rgba(0, 0, 0, 0)" and .layout.paneBackground != "transparent")}' "$T/l.json")"
    assert_eq "$(jq -c '{error, viewport, overlap, listOverflowX, paneOpaque}' <<<"$got")" '{"error":null,"viewport":1365,"overlap":false,"listOverflowX":"auto","paneOpaque":true}' || { echo "$s: $got"; _da_down; return 1; }
  done
  _da_down
}

# The Skills rows at 1365, 1512 and 1920 wide, light and dark, with a skill open after
# scrolling (a real browser: jsdom has no layout). Each row is its name whole on the first line,
# with its kind and changed time at the right of that line; its description is under the name,
# clamped to two lines, and over 60% of the row's width; no row is over 96 px; Loaded by is not
# in a row (the pane has it); and nothing runs under the pane. The first draw of the rows is
# timed on a 1,600-skill feed at 1512 wide: the feed's JSON to the first painted row, headless
# Chrome. DASH_SHOTS_DIR, when set, keeps each view's screenshot there.
test_dash_app_skills_list_fits_and_clamps_at_1365_1512_1920() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  local fails=0 w s got
  [ -z "${DASH_SHOTS_DIR:-}" ] || mkdir -p "$DASH_SHOTS_DIR"
  CONTRAST_ONLY=skills-open-1365,skills-open-1512,skills-open-1920 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" "${DASH_SHOTS_DIR:-}" > "$T/l.json"
  assert_eq "$(jq -c .errors "$T/l.json")" "[]" || { _da_down; return 1; }
  for w in 1365 1512 1920; do
    for s in light dark; do
      got="$(jq -c --arg v "skills-open-$w" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s).layout
        | {viewport, overlap, listFits, paneOpaque: (.paneBackground != "rgba(0, 0, 0, 0)" and .paneBackground != "transparent"),
           rows: (.rows | length), tallest_row: ([.rows[].height] | max | floor),
           name_lines: ([.rows[].nameLines] | max), names_whole: ([.rows[] | (.nameClipped | not) and (.nameClamped | not)] | all),
           desc_lines: ([.rows[].descLines] | max), desc_share: ((([.rows[].descShare] | min) * 100) | floor),
           desc_below_name: ([.rows[].descBelowName] | all), meta_on_first_line: ([.rows[].metaOnFirstLine] | all),
           loaded_in_row: ([.rows[].loadedInRow] | any)}' "$T/l.json")"
      echo "measured $w $s: $got" >&2
      assert_eq "$(jq -c '[.viewport, .overlap, .listFits, .paneOpaque, (.rows >= 6), (.tallest_row <= 96), (.name_lines <= 2), .names_whole, (.desc_lines <= 2), (.desc_share >= 60), .desc_below_name, .meta_on_first_line, (.loaded_in_row | not)]' <<<"$got")" "[$w,false,true,true,true,true,true,true,true,true,true,true,true]" || fails=1
    done
  done
  local big="$T/big"
  cp -r "$CEL_ROOT/tests/fixtures/dash-v2" "$big"
  # the clones are installed (workspace) skills, as most of the real box is: the screen opens on Installed, so a page of rows draws
  jq '.skills = [.skills[0]] + [range(1; 1600) as $i | .skills[0] + {name: "skill-\($i)", path: "/x/skill-\($i)/SKILL.md", kind: "workspace"}]' "$big/skills.json" > "$big/skills.new" && mv "$big/skills.new" "$big/skills.json"
  CONTRAST_ONLY=skills CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$big" "" > "$T/t.json"
  got="$(jq -c '[.views[] | select(.view == "skills") | ((.render.rowsAt - .render.feedAt) * 10 | round / 10)]' "$T/t.json")"
  echo "first rows drawn, 1,600-skill feed at 1512, [light, dark] ms: $got" >&2
  _da_down
  return "$fails"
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
    "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" "$T/shots")" || true
  if [ -z "$out" ] || printf '%s' "$out" | jq -e .error >/dev/null 2>&1; then
    echo "the browser walk did not finish: $(printf '%s' "${out:-no output}" | head -c 800)" >&2
    _da_down
    return 1
  fi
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
  # Home is cards, and only ones with something in them: the asks, the approved PR, the stuck one; no PR table
  assert_eq "$(j -c '.cards[0:3]')" '["Needs you","Ready to land","Stuck"]'
  assert_eq "$(j .table)" "0"
  # the rail: Home current; the Inbox count is its entries (the six asks group into four), the other counts from the shell feed
  assert_eq "$(j .current)" "Home"
  assert_eq "$(j .inboxCount)" "4"
  # Home's card rows: one line each, cut with an ellipsis, the whole text in the title
  assert_eq "$(j '.homeRows.rows > 0')" "true"
  assert_eq "$(j -c '.homeRows | [.multiline, .uncut, .untitled, .metas > 0, .hiddenMeta]')" "[0,0,0,true,0]"
  # Needs you: a long title runs to a second line and never a third
  assert_eq "$(j -c '.homeRows | [.needs > 0, .needsTwo > 0, .needsOverTwo]')" "[true,true,0]"
  # and on a phone (360 wide) each row's status is still on screen beside a long title, nothing scrolls sideways
  assert_eq "$(j -c '.homePhone | [.loaded, .rows > 0, .hidden, .sideways]')" '[true,true,[],false]'
  [ "$(j .light)" != "$(j .dark)" ] || { echo "dark scheme painted the light background"; _da_down; return 1; }
  assert_eq "$(j .backlogH1)" "Backlog"
  assert_eq "$(j .backlogCurrent)" "Backlog 4"
  assert_eq "$(j -c .listbox)" '["All workspaces","alpha","bundle"]'
  # the search finds an action by its word; Escape clears the search, a second closes it
  assert_eq "$(j -c '[.paletteOpen, .paletteStart, .paletteCleared, .paletteClosed]')" '[true,["Give work"],"",true]'
  # the rail's Settings line: closed by default; Enter opens the colour scheme, Classic and the build, Enter shuts them, focus stays on the line
  assert_eq "$(j -c '[.settingsClosed, .settingsOpen, .settingsHasClassic, .settingsFocusKept, .settingsShut]')" "[true,true,true,true,true]"
  assert_eq "$(j -c '.walk[0:12]')" "$(jq -nc '[
    "Tab -> a Skip to content @ /",
    "Tab -> button Search or do… @ /",
    "Tab -> a Home @ /",
    "ArrowDown -> a Inbox @ /",
    "ArrowDown -> a Activity @ /",
    "ArrowDown -> a Pull requests @ /",
    "ArrowDown -> a Runs @ /",
    "ArrowDown -> a Backlog @ /",
    "Enter -> h1 Backlog @ /backlog",
    "h -> h1 Home @ /",
    "Enter -> option All workspaces @ /",
    "Enter -> combobox Workspace @ /?ws=alpha"
  ]')"
  # on Home, Tab from the heading reaches the first card's link to the Inbox
  assert_contains "$(j '.walk[12]')" "Tab -> a All "
  assert_contains "$(j '.walk[12]')" " in Inbox @ /?ws=alpha"
  # the decisions screen: the waiting list in answering order, the card with
  # its recommendation checked, j to move, Enter into the choice, the board
  assert_eq "$(j .decisions.loaded)" "true"
  assert_eq "$(j -c .decisions.entries)" '["widget#31: migration renames a column","gadget run 58: device QA image is missing the Android 15 emulator","gadget: react-native 0.80 upgrade","widget-web run 139: scope grew past the ask"]'
  assert_eq "$(j .decisions.card)" "widget#31: migration renames a column"
  assert_eq "$(j .decisions.position)" "1 of 4"
  assert_eq "$(j .decisions.checked)" "Split it into add, backfill, then drop recommended"
  assert_eq "$(j -c .decisions.tabs)" '["Asks 4","To-dos 0","Deferred 0","Notices 3"]'
  assert_eq "$(j .decisions.afterJ)" "gadget run 58: device QA image is missing the Android 15 emulator"
  assert_contains "$(j .decisions.enter)" "radio Split it into add, backfill, then drop"
  assert_eq "$(j .decisions.notices)" "3"
  # the risk checkpoint: the calls newest first, the gate's meters, record-only, a call selected, Enter into its
  # detail with its labelling buttons drawn disabled, and Escape back to its row
  assert_eq "$(j .risk.loaded)" "true"
  assert_eq "$(j -c .risk.calls)" '["widget#433","widget#431","widget#432","widget#429","widget#430","widget#427","widget#428","widget#425","widget#426","widget#423","widget#424","widget#421","widget#422","widget#388"]'
  assert_eq "$(j -c .risk.meters)" '["Matching calls 9","Risky PRs caught 2","Correct blocks 1"]'
  assert_contains "$(j .risk.banner)" "Record-only. These calls change nothing"
  assert_eq "$(j .risk.detail)" "widget#421 · called ask (8)"
  assert_eq "$(j .risk.detailFocus)" "true"
  assert_eq "$(j -c .risk.labels)" "[\"I'd land disabled\",\"I'd ask disabled\",\"I'd block disabled\"]"
  assert_eq "$(j .risk.afterEscape)" "option widget#421 true"
  # the backlog: rank order per product, read only, an item selected, Enter into its detail with nothing to press,
  # and Escape back to its row
  assert_eq "$(j .backlog.loaded)" "true"
  assert_eq "$(j -c .backlog.items)" '["widget (alpha) · rank 1 Sign-in remembers the last workspace","widget (alpha) · rank 3 Dark mode for the settings page","widget (alpha) · rank 4 Retire the legacy importer","gadget (alpha) · rank 1 Offline queue for uploads"]'
  assert_contains "$(j .backlog.banner)" "Alt and the up and down arrows rank the selected item."
  assert_eq "$(j .backlog.rowsFit)" "true"
  assert_eq "$(j .backlog.detail)" "b1 · Sign-in remembers the last workspace"
  assert_eq "$(j .backlog.detailFocus)" "true"
  assert_eq "$(j -c .backlog.detailButtons)" '["Sign off","Move up","Move down","Drop"]'
  assert_eq "$(j -c .backlog.criteria)" '["Signing in opens the last workspace Evidence: unit test","A removed workspace falls back to the default Evidence: screenshot"]'
  assert_eq "$(j .backlog.afterEscape)" "option Sign-in remembers the last workspace true"
  # the Pull requests screen at 1440x900: its four groups in order with their counts inline (Ready to land is approved PRs, as
  # Home lists them), every PR a card in View: cards (one with no picture says why), a video badge, each card's action;
  # Enter on the widget#7 card opens the PR page
  assert_eq "$(j -c .pulls.groups)" '["Ready to land 2: 2","Needs review 1: 1","Waiting on agent 1: 1","Conflicting 1: 1"]'
  assert_eq "$(j -c .pulls.cards)" '["widget#7","gadget#3","widget#9","widget#10","widget#8"]'
  assert_eq "$(j .pulls.videoBadges)" "1"
  assert_eq "$(j .pulls.pictures)" "2"
  assert_eq "$(j -c .pulls.noShots)" '["No visuals: this PR does not change what users see","No screenshots attached · UI PRs must add them","No visuals: this PR does not change what users see"]'
  # every card has Land, disabled with its reason where it is held: widget#7 ready; gadget#3 CI running; widget#9 waiting on
  # review; widget#10 changes asked; widget#8 in conflict (so Ask to rebase too)
  assert_eq "$(j -c .pulls.actions)" '["Land","Open","Land","CI running","Open","Land","Waiting on review","Open","Land","Changes asked","Open","Land","Conflicts","Ask to rebase","Open"]'
  assert_eq "$(j .pulls.opened)" "true"
  assert_eq "$(j .pulls.heading)" "widget#7 · Sign-in remembers the last workspace"
  assert_eq "$(j .pulls.video)" "true"
  assert_eq "$(j -c .pulls.pair)" '["Before: before.png","After: after.png"]'
  assert_contains "$(j -c .pulls.criteria)" "Reopens the last workspace on sign-in"
  assert_contains "$(j .pulls.risk)" "UI paths changed and no QA result"
  assert_eq "$(j .pulls.approve)" "true"
  # the runs screen at 1280x800: the table fits the width and each row is a line of ask with its id under it; the Shared agents below
  # every handover field clear of the terminal pane
  assert_eq "$(j .runs.loaded)" "true"
  assert_eq "$(j .runs.sharedBelow)" "true"
  assert_eq "$(j '.runs.shared[0]')" "shared:reviewer taking jobs"
  assert_contains "$(j '.runs.shared[1]')" 'shared:qa stopped by the owner at '
  assert_eq "$(j -c .runs.list)" '{"sideways":false,"rows":[true,true,true,true]}'
  assert_eq "$(j .runs.view)" "true"
  assert_eq "$(j -c .runs.fields)" '[]'
  assert_eq "$(j .runs.strip)" "true"
  # the accounts screen: each pool's state in cel's words, the saved-not-applied sentence, Apply enabled, its question asked and Escape back to Apply
  assert_eq "$(j -c '[.accounts.loaded, .accounts.pools[0], (.accounts.pools[1] | startswith("Pool personal: Full until ")), .accounts.dialog]')" '[true,"Pool work: Has room",true,true]'
  assert_eq "$(j .accounts.state)" "Saved, not applied yet: every agent still uses every account. Apply to start."
  assert_eq "$(j .accounts.applyDisabled)" "false"
  assert_eq "$(j .accounts.afterEscape)" "button Apply"
  # /pipelines opens the product's Pipeline tab, with the address moved there
  assert_eq "$(j .pipelines.loaded)" "true"
  assert_eq "$(j .pipelines.at)" "/product?product=alpha%2Fwidget&tab=pipeline"
  assert_eq "$(j .pipelines.tab)" "Pipeline"
  # the Agents screen: every agent on the box is a row (the workspaces' and the box's core), the first one's detail beside it
  # with its facts, J moves to the next row's detail, a product chip narrows the list, and the rows draw within the
  # one-second budget of the page's request
  assert_eq "$(j .agents.loaded)" "true"
  assert_eq "$(j -c .agents.names)" '["widget-orch","widget-lead","widget-docs","widget-pr-8-review","core"]'
  assert_eq "$(j .agents.detail)" "widget-orch"
  # Route names the gateway route only here, in the detail; the list and Runs on give the model's one name
  assert_eq "$(j -c .agents.facts)" '["State","Doing","Runs on","Route","Bills","Memory","Running","Cost"]'
  assert_eq "$(j .agents.afterJ)" "widget-lead"
  # from the keyboard: Enter goes into the detail, Tab reaches Message, Enter opens its box, Escape is back on the row
  assert_eq "$(j .agents.enterDetail)" "true"
  assert_eq "$(j -r '.agents.tabs[-1]')" "button Message"
  assert_eq "$(j .agents.messageBox)" "true"
  assert_eq "$(j -r .agents.afterEscape)" "option widget-lead true"
  assert_eq "$(j -c .agents.narrowed)" '["widget-orch","widget-lead","widget-docs","widget-pr-8-review"]'
  assert_eq "$(j '.agents.opensMs < 1000')" "true"
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then cp "$T"/shots/app-*.png "$CEL_DASH_SHOTS"/ 2>/dev/null || true; fi
  assert_eq "$(j .room)" "/classic?ws=alpha#room=alpha-orch"
  assert_eq "$(j .roomFresh)" "/classic#room=bundle-orch"
  _da_down
}

# A RISK-CHECKPOINT QUESTION AT PHONE WIDTH: a PR's question as
# tools/checkpoint/labels.py ask writes it (two signals, each with its line) on
# the Decisions screen, in a real browser 390 px wide. Every line break of what
# happened is shown - the lead, each paragraph, each signal a line of its own -
# and nothing runs off the side. CEL_TEST_DASH_CARD=<file of card fields> looks
# at that card instead of the fixture's, and CEL_DASH_SHOTS keeps the picture.
test_dash_app_checkpoint_card_keeps_its_lines_at_phone_width() {
  _da_boot
  local card out
  if [ -n "${CEL_TEST_DASH_CARD:-}" ]; then card="$(cat "$CEL_TEST_DASH_CARD")"; else
    card="$(_ck_ask_input | python3 "$CEL_ROOT/tools/checkpoint/labels.py" ask)"; fi
  jq -n --argjson c "$card" '{at: "2026-12-08T10:00:00.000Z", loading: [], unavailable: [], items: [$c + {id: "1796000000000000001",
    ts: "2026-12-08T09:00:00+00:00", to: "owner", from: "checkpoint", kind: "decision", workspace: "alpha", asker: "checkpoint",
    age_secs: 3600, urgent: false, blocks: "", prs: [], topic: "owner", answerable: true, mine: true, me: null}]}' > "$T/feed.json"
  out="$(CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-card-phone.mjs" \
    "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" "$T/feed.json" "$T/shots/app-checkpoint-card-phone.png")"
  if printf '%s' "$out" | jq -e .skip >/dev/null 2>&1; then
    echo "SKIP: $(printf '%s' "$out" | jq -r .skip) - set CEL_TEST_CHROME" >&2
    _da_down
    [ -z "${CI:-}" ] && return 2
    return 1
  fi
  j() { printf '%s' "$out" | jq -r "$@"; }
  assert_eq "$(j .loaded)" "true" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(j -c .errors)" "[]" || { _da_down; return 1; }
  assert_eq "$(j .title)" "$(jq -r .title <<<"$card")" || { _da_down; return 1; }
  assert_eq "$(j .width)" "390" || { _da_down; return 1; }
  # the lines the browser lays out are the card's own: its lead, a blank line,
  # each group's heading and each PR's row
  assert_eq "$(j -c .happened)" "$(jq -c '.happened | split("\n")' <<<"$card")" || { _da_down; return 1; }
  [ "$(j '.happened | length')" -ge 5 ] || { echo "the card is one paragraph: $(j -c .happened)"; _da_down; return 1; }
  assert_eq "$(j .pageOverflow)" "0" || { _da_down; return 1; }
  [ "$(j .cardOverflow)" -le 0 ] || { echo "the card runs $(j .cardOverflow)px off the side"; _da_down; return 1; }
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then cp "$T"/shots/app-checkpoint-card-phone.png "$CEL_DASH_SHOTS"/ 2>/dev/null || true; fi
  _da_down
}

# The risk checkpoint's feed, the record page: each workspace's
# .cel/checkpoint/<product>.jsonl as tools/checkpoint/gate.py's page gives it -
# one call per head, the latest label per call, a timeout only while its head
# was never called, the gate counted from the labelled calls of the last 90
# days since the last reset, the resets log, the replays and each call's
# evidence - in the shape docs/checkpoint-feed.schema.json documents. A record
# that cannot be read is named, never drawn as no calls.
_da_schema() { python3 "$CEL_ROOT/tests/lib/json_schema.py" "$CEL_ROOT/docs/checkpoint-feed.schema.json" "$@"; }
# THE SAME NUMBERS AS `cel checkpoint gate --json` on the same record: every
# field the product shares with the command's object, and every row of the
# last 90 days (the only ones the page sends), equal.
_da_same_as_gate() { # <feed> <product>
  local want got
  want="$("$CEL_ROOT/bin/cel" checkpoint gate --workspace alpha --product "$2" --json)" || { echo "cel checkpoint gate failed"; return 1; }
  want="$(jq -cS '.[0] | del(.file, .at)' <<<"$want")"
  got="$(jq -cS --arg p "$2" '([.calls[] | select(.product == $p and .kind == "call") | del(.ws, .product, .kind, .made, .evidence)]
      | sort_by(.at, .id)) as $rows | .products[] | select(.product == $p) | del(.ws, .at, .last_call, .mode, .older_calls) + {rows: $rows}' <<<"$1")"
  want="$(jq -cS '.rows |= (map(select(.window)) | sort_by(.at, .id))' <<<"$want")"
  [ "$got" = "$want" ] || { diff <(jq -S . <<<"$want") <(jq -S . <<<"$got") | head -40; return 1; }
}
test_dash_app_checkpoint_feed_reads_calls_labels_and_the_gate() {
  export CEL_DASH_REREAD_FLOOR_MS=1 # a changed record is counted at the next ask: what is judged here is the numbers
  _da_boot
  local d="$T/alpha/.cel/checkpoint" f out
  mkdir -p "$d/gadget.jsonl"
  f="$d/widget.jsonl"
  h() { printf '%040d' "$1"; }
  ago() { date -u -d "-$1 days" +%Y-%m-%dT%H:%M:%SZ; }
  call() { # <pr> <call> <days ago> [floors-json]
    jq -nc --argjson pr "$1" --arg c "$2" --arg at "$(ago "$3")" --arg h "$(h "$1")" --argjson fl "${4:-[]}" \
      '{kind: "call", id: "widget#\($pr)@\($h)", at: $at, repo: "widget", pr: $pr, head: $h, call: $c, score: 10,
        floors: $fl, points: [], process: [], reasons: [], rules: "r1", mode: "record", via: "land", by: "widget-orch", overlay: true}'
  }
  label() { # <pr> <label>
    jq -nc --argjson pr "$1" --arg l "$2" --arg h "$(h "$1")" '{kind: "label", id: "widget#\($pr)@\($h)", label: $l, by: "geoff", note: "as it was"}'
  }
  {
    call 1 land 5; label 1 ask
    call 2 land 4; label 2 land
    call 3 ask 3; label 3 land; label 3 ask
    call 4 block 2 '[{"case":"ship-infra","floor":"ask","evidence":[{"file":".github/workflows/ci.yml","what":"a CI workflow"}]}]'; label 4 block
    call 5 ask 1; label 5 land
    call 6 land 0; call 6 block 0; label 6 unlabelled
    jq -nc --arg h "$(h 6)" '{kind: "outcome", id: "widget#6@\($h)", outcome: "land", happened: "landed unchanged"}'
    jq -nc --arg h "$(h 6)" --arg at "$(ago 0)" '{kind: "timeout", id: "widget#6@\($h)", at: $at, repo: "widget", pr: 6, head: $h, budget_seconds: 60}'
    jq -nc --arg h "$(h 7)" --arg at "$(date -u -d '-30 minutes' +%Y-%m-%dT%H:%M:%SZ)" '{kind: "timeout", id: "widget#7@\($h)", at: $at, repo: "widget", pr: 7, head: $h, budget_seconds: 60}'
    call 8 land 100; label 8 land
    jq -nc --arg h "$(h 9)" --arg at "$(ago 100)" '{kind: "timeout", id: "widget#9@\($h)", at: $at, repo: "widget", pr: 9, head: $h, budget_seconds: 60}'
    # no repo: not a call of a PR head, so neither it nor its label counts
    jq -nc --arg at "$(ago 1)" '{kind: "call", id: "widget#20@x", at: $at, pr: 20, head: "x", call: "land", floors: []}'
    jq -nc '{kind: "label", id: "widget#20@x", label: "block", by: "geoff"}'
    printf '{"kind":"call","torn\n'
  } > "$f"
  out="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/checkpoint?ws=alpha")"
  j() { printf '%s' "$out" | jq -r "$@"; }
  _da_schema <<<"$out" || { _da_down; return 1; }
  assert_eq "$(j -c .unavailable)" '["checkpoint:alpha/gadget"]'
  assert_eq "$(j -c '[.products[] | [.product, (.unavailable // false), (.calls // 0), (.older_calls // 0)]] | sort')" '[["gadget",true,0,0],["widget",false,6,1]]'
  # the last 90 days only: call 8 and the timeout on #9 are older
  assert_eq "$(j -c '[.calls[] | "\(.pr):\(.kind):\(.call // "-"):\(.result // "-")"]')" \
    '["6:call:land:-","7:timeout:-:-","5:call:ask:cautious","4:call:block:match","3:call:ask:match","2:call:land:match","1:call:land:unsafe"]'
  assert_eq "$(j '.calls[] | select(.pr == 6) | .happened')" "landed unchanged"
  assert_eq "$(j -c '.products[] | select(.product == "widget") | [.gate.matches, .gate.score_decided_caught, .gate.floor_caught, .gate.correct_blocks, .window.unsafe_misses, .gate.cautious_misses_last_50, .labelled, .unlabelled]')" \
    '[3,1,1,1,1,1,5,1]'
  assert_eq "$(j -c '.products[] | select(.product == "widget") | .table')" '{"land":{"land":1,"ask":1,"block":0},"ask":{"land":1,"ask":1,"block":0},"block":{"land":0,"ask":0,"block":1}}'
  assert_eq "$(j -c '.products[] | select(.product == "widget") | [.reset.pr, .reset.label, (.resets | length), .gate.met, .rules, .gate.overlay]')" '[1,"ask",1,false,"r6",true]'
  # each call's evidence and who made it, as it was recorded
  assert_eq "$(j -c '.calls[] | select(.pr == 4) | [.decided, .floors, .evidence.floors[0].evidence[0].file, .made.via, .made.by, .note, .counted]')" \
    '["floor",["ship-infra"],".github/workflows/ci.yml","land","widget-orch","as it was",true]'
  _da_same_as_gate "$out" widget || { _da_down; return 1; }
  # A replay under new rules that found an unsafe miss resets every count: the
  # resets log has both, newest last, the replay is listed with its result, and
  # the numbers are still exactly the command's.
  jq -nc --arg at "$(date -u -d '-12 hours' +%Y-%m-%dT%H:%M:%SZ)" --arg h "$(h 3)" \
    '{kind: "replay", id: "replay:r5@\($at)", at: $at, rules: "r5", from: ["r1"], replayed: 5, changed: 1,
      unsafe: ["widget#3@\($h)"], new_unsafe: ["widget#3@\($h)"], unreplayable: [], reset: true, result: "reset",
      calls: [{id: "widget#3@\($h)", was: "ask", now: "land", score: 10, label: "ask", result: "unsafe", new: true}]}' >> "$f"
  out="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/checkpoint?ws=alpha")"
  _da_schema <<<"$out" || { _da_down; return 1; }
  assert_eq "$(j -c '.products[] | select(.product == "widget") | [.reset.why, .reset.rules, .gate.matches, .gate.correct_blocks, .labelled, [.resets[].why]]')" \
    '["rules change","r5",0,0,5,["unsafe miss","rules change"]]'
  assert_eq "$(j -c '.products[] | select(.product == "widget") | .replays[0] | [.rules, .result, .calls[0].now]')" '["r5","reset","land"]'
  _da_same_as_gate "$out" widget || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/checkpoint?ws=nope")" "400"
  _da_down
}

# The browser walk's checkpoint fixture is in the documented shape too.
test_dash_app_checkpoint_fixture_is_the_documented_shape() {
  _da_schema "$CEL_ROOT/tests/fixtures/dash-v2/checkpoint.json"
}

# A RECORD OF 1,000 CALLS LOADS IN UNDER A SECOND: a generated record of 1,000
# calls in the last 90 days and 200 older ones, every call carrying floors
# with evidence, points, signals and gates as a real one does, two in three
# labelled. The page's whole computation (`gate.py page`: start, read, count,
# write) takes under a second of CPU, the best of three - CPU time, not the
# clock, so a box busy with other suites does not decide it; and the
# dashboard serves it cold (no cached page) within the feed's own deadline.
# Only the 1,000 are sent, the 200 counted as older; its numbers are still
# the command's.
test_dash_app_checkpoint_feed_loads_a_thousand_calls_in_under_a_second() {
  _da_boot
  local f="$T/alpha/.cel/checkpoint/widget.jsonl" out i t base best=9
  mkdir -p "${f%/*}"
  python3 - "$f" <<'PY' || { _da_down; return 1; }
import json, sys
from datetime import datetime, timedelta, timezone
now = datetime.now(timezone.utc).replace(microsecond=0)
calls = ["land", "ask", "block"]
with open(sys.argv[1], "w") as fh:
    for i in range(1200):
        j = i - 200  # the 200 before the window, then the 1,000 in it
        h = "%040x" % (i + 1)
        cid = "widget#%d@%s" % (i + 1, h)
        c = calls[j % 3]
        at = now - timedelta(days=100, minutes=-j) if j < 0 else now - timedelta(minutes=120 * (1000 - j))
        floors = [{"case": "ship-infra", "group": "Shipping", "title": "CI, deploy, infrastructure", "tier": "T1", "floor": "ask",
                   "decide_first": False, "evidence": [{"file": ".github/workflows/ci-%d.yml" % k, "what": "a CI workflow"} for k in range(3)]}] if i % 5 == 0 else []
        fh.write(json.dumps({
            "kind": "call", "id": cid, "at": at.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "workspace": "alpha", "product": "widget", "repo": "widget", "pr": i + 1, "head": h, "base": "main", "base_sha": "b" * 40,
            "merge_base": "b" * 40, "author": "widget-bot", "mode": "record", "via": "land", "by": "widget-orch", "role": "solo", "rules": "r1",
            "call": c, "score": [8, 25, 64][j % 3], "band": c, "floors": floors,
            "points": [{"signal": "changed-lines", "points": 8, "detail": "over 150 changed lines (212)"},
                       {"signal": "coverage", "points": 10, "detail": "unknown on code files (no coverage report is read yet)"}],
            "process": [{"signal": "untested-area", "detail": "src/area-%d.ts is named by no test file" % i}] if c == "ask" else [],
            "t0": {"mode": "ask", "cases": []}, "overlay": True, "gates": {"checks": "green", "approval": "approved", "qa": "none"},
            "signals": {"files": 12, "changed_lines": 212, "code_files": 7, "ui_files": 1, "t2_cases": [], "suppressions_added": [],
                        "author_kind": "own", "review_rounds": 1, "changes_rounds": 0, "gate_failures": 0,
                        "reverted_files": [], "coverage": None, "owned_files": None, "scope_drift": None,
                        "files_list": ["src/area-%d/file-%d.ts" % (i, k) for k in range(12)]},
            "reasons": ["+8 changed-lines (over 150 changed lines (212))", "+10 coverage (unknown on code files)"]}) + "\n")
        if j % 3:
            fh.write(json.dumps({"kind": "label", "id": cid, "label": calls[(j * 7) % 3], "by": "geoff", "via": "dashboard",
                                 "at": now.strftime("%Y-%m-%dT%H:%M:%SZ"), "note": "confirmed"}) + "\n")
PY
  local cpu wall
  cpu="$(python3 -c '
import resource, subprocess, sys
best = 9.0
for _ in range(3):
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    subprocess.run(sys.argv[1:], stdout=subprocess.DEVNULL, check=True)
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    best = min(best, after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime)
print("%.3f" % best)' python3 "$CEL_ROOT/tools/checkpoint/gate.py" page "$f")" || { _da_down; return 1; }
  base="$(date +%s)"
  for i in 1 2 3; do
    touch -d "@$((base - 60 * i))" "$f" # a new mtime each time: no cached page
    t="$(curl -sf -m 20 -o "$T/feed" -w '%{time_total}' "http://127.0.0.1:$DASH_PORT/api/v2/checkpoint?ws=alpha")" || { _da_down; return 1; }
    best="$(python3 -c 'import sys; print(min(float(sys.argv[1]), float(sys.argv[2])))' "$best" "$t")"
  done
  wall="$best"
  echo "1,000-call record (and 200 older): $(wc -c < "$f") bytes on disk, $(wc -c < "$T/feed") bytes served; gate.py page ${cpu}s CPU; best cold read ${wall}s at load $(cut -d' ' -f1 /proc/loadavg)" >&2
  out="$(cat "$T/feed")"
  assert_eq "$(jq -c '[(.calls | length), (.products[0].calls), (.products[0].older_calls), (.products[0].labelled)]' <<<"$out")" \
    '[1000,1000,200,666]' || { _da_down; return 1; }
  python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 1.0 else 1)' "$cpu" || { echo "the 1,000-call page took ${cpu}s of CPU"; _da_down; return 1; }
  python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 5.0 else 1)' "$wall" || { echo "the 1,000-call feed took ${wall}s to serve"; _da_down; return 1; }
  _da_schema <<<"$out" || { _da_down; return 1; }
  _da_same_as_gate "$out" widget || { _da_down; return 1; }
  _da_down
}

# The first list is good. Its refresh has already committed to failing when
# we replace a watched file. That next ask must wait for a *new* read.
test_dash_app_backlog_moved_during_a_failing_refresh() {
  export CEL_DASH_SNAPSHOT_FAST_MS=20000 CEL_DASH_BACKLOG_TTL_MS=1 CEL_DASH_BACKLOG_STALE_MS=1 CEL_DASH_REREAD_FLOOR_MS=1
  _da_boot
  local url="http://127.0.0.1:$DASH_PORT/api/v2/backlog?ws=alpha" i
  printf 'name: alpha\nproducts:\n  - {name: widget}\n  - {name: gadget}\n' > "$T/alpha/workspace.yaml"
  cat > "$T/bin/cel" <<'SH'
#!/usr/bin/env bash
if [ "$1 $2" = 'backlog list' ] && [ -f "${0%/*}/fail" ]; then
  # Only the working list signals: an archive failure alone is not a
  # failed backlog, and the three child processes can start in any order.
  case " $* " in *' --done '*|*' --archived '*) printf '[]'; exit 0 ;; esac
  touch "${0%/*}/reading"
  sleep 5
  exit 1
fi
printf '[]'
SH
  # the server may have read the workspace file as it was at boot: ask until it has this one
  local first; for i in {1..40}; do
    first="$(curl -fsS -m 20 "$url" | jq -c '[.products[].state]')"
    [ "$first" != '["read","read"]' ] || break
    sleep 0.25
  done
  assert_eq "$first" '["read","read"]' || return 1
  touch "$T/bin/fail"
  curl -fsS -m 20 "$url" >/dev/null
  for i in {1..100}; do [ ! -f "$T/bin/reading" ] || break; sleep 0.02; done
  [ -f "$T/bin/reading" ] || { echo 'no refresh in flight'; return 1; }
  rm "$T/bin/fail"
  cp "$T/alpha/workspace.yaml" "$T/next"; printf '\n' >> "$T/next"
  mv "$T/next" "$T/alpha/workspace.yaml"
  assert_eq "$(curl -fsS -m 20 "$url" | jq -c '[.products[].state]')" '["read","read"]' || return 1
  _da_down
}

# The backlog's feed: each workspace's `cel backlog list --all --json` in rank
# order per product, each linked PR with its plain review and each extra
# slot's from .cel/solo-reviews.json. A backlog that does not read, or a
# reviews file that does not parse, is named - never drawn as no items or no
# review; a refresh that fails after a good read keeps the items, stale with
# the time of that read, until the stale limit makes it unavailable.
test_dash_app_backlog_feed_reads_items_reviews_and_says_what_failed() {
  # This test checks the completed read, not the fast path's loading state.
  export CEL_DASH_SNAPSHOT_FAST_MS=20000
  export CEL_DASH_BACKLOG_TTL_MS=300 CEL_DASH_BACKLOG_STALE_MS=3000 CEL_DASH_REREAD_FLOOR_MS=1  # a change is read again at once (the floor only spaces re-reads of a busy source)
  _da_boot
  local out good i
  printf 'name: alpha\nproducts:\n  - {name: widget}\n  - {name: gadget}\n' > "$T/alpha/workspace.yaml"
  mkdir -p "$T/alpha/.cel"
  printf '{"widget#7":{"verdict":"changes","by":"widget-pr-7-review","head":"%040d","note":"no test"},"widget#7/review-security":{"verdict":"approved","head":"%040d"}}' 0 0 > "$T/alpha/.cel/solo-reviews.json"
  cat > "$T/bin/cel" <<'SH'
#!/usr/bin/env bash
if [ "$1 $2" = "backlog list" ]; then
  [ -f "${0%/*}/backlog-fails" ] && exit 1
  case " $* " in *" --done "*|*" --archived "*) printf '[]'; exit 0 ;; esac
  printf '%s' '[{"id":"b9","product":"gadget","title":"g","rank":1,"status":"ready","prs":[]},{"id":"b2","product":"widget","title":"two","rank":2,"status":"proposed"},{"id":"b1","product":"widget","title":"one","rank":1,"status":"building","prs":[{"repo":"widget","number":7,"url":null},{"repo":"widget","number":8,"url":null}]}]'
  exit 0
fi
printf '[]'
SH
  ask() { out="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/backlog?ws=alpha")"; }
  j() { printf '%s' "$out" | jq -r "$@"; }
  # never read: unavailable, not empty
  touch "$T/bin/backlog-fails"
  ask
  assert_eq "$(j -c '[.unavailable, .items, [.products[] | "\(.name):\(.state)"]]')" '[["backlog:alpha"],[],["widget:unavailable","gadget:unavailable"]]'
  rm "$T/bin/backlog-fails"; sleep 0.4
  ask
  assert_eq "$(j -c '[.items[] | "\(.product)/\(.id)/\(.rank)"]')" '["widget/b1/1","widget/b2/2","gadget/b9/1"]'
  assert_eq "$(j -c '[.items[0].prs[] | [.number, (.review.verdict // null), [.slots[] | "\(.slot):\(.verdict)"]]]')" '[[7,"changes",["review-security:approved"]],[8,null,[]]]'
  assert_eq "$(j -c '[.products[] | "\(.name):\(.state):\(.as_of)"]')" '["widget:read:null","gadget:read:null"]'
  assert_eq "$(j -c '[.loading, .unavailable]')" '[[],[]]'
  good="$(date +%s)"
  # good, then failing: the old items, stale with the time of the good read
  touch "$T/bin/backlog-fails"
  for i in $(seq 1 20); do sleep 0.4; ask; [ "$(j '.products[0].state')" = stale ] && break; done
  assert_eq "$(j -c '[.products[] | .state] + [(.items | length)] + .unavailable')" '["stale","stale",3]'
  [ "$(( $(date -d "$(j '.products[0].as_of')" +%s) - good ))" -le 1 ] || { echo "as_of $(j '.products[0].as_of') is not the good read's time"; _da_down; return 1; }
  # and past the stale limit with no good read: unavailable
  for i in $(seq 1 20); do sleep 0.4; ask; [ "$(j '.products[0].state')" = unavailable ] && break; done
  assert_eq "$(j -c '[.unavailable, .items, [.products[] | .state]]')" '[["backlog:alpha"],[],["unavailable","unavailable"]]'
  rm "$T/bin/backlog-fails"; sleep 0.4
  # With an expired good result the feed refreshes in the background.
  # Two quick asks can both see the old failure. Change a watched input so
  # this request waits for the recovered read, however slow the fake cel is.
  printf '\n' >> "$T/alpha/workspace.yaml"
  ask
  assert_eq "$(j -c '[.products[] | .state]')" '["read","read"]'
  printf '{"widget#7":' > "$T/alpha/.cel/solo-reviews.json"
  ask
  assert_eq "$(j -c .unavailable)" '["reviews:alpha"]'
  assert_eq "$(j -c '[.items[0].prs[] | [.review, .slots]]')" '[[null,[]],[null,[]]]'
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/backlog?ws=nope")" "400"
  _da_down
}

# THE RAIL'S COUNTS AND HOST CARD (/api/v2/shell), from the real server: the backlog count is the items its screen lists as
# open, read through the same feed. A backlog never read is null, never 0; once read, its count stays on the rail with its age
# when the Backlog itself goes stale (past CEL_DASH_BACKLOG_STALE_MS) - never ? again. The host card has the box's load, RAM,
# sandboxes and spend.
test_dash_app_shell_feed_counts_what_the_screens_show_and_keeps_the_last_read_with_its_age() {
  export CEL_DASH_BACKLOG_TTL_MS=300 CEL_DASH_BACKLOG_STALE_MS=600
  _da_boot
  local out i
  printf 'name: alpha\nproducts:\n  - {name: widget}\n' > "$T/alpha/workspace.yaml"
  cat > "$T/bin/cel" <<'SH'
#!/usr/bin/env bash
if [ "$1 $2" = "backlog list" ]; then
  [ -f "${0%/*}/backlog-fails" ] && exit 1
  case " $* " in *" --done "*|*" --archived "*) printf '[]'; exit 0 ;; esac
  printf '%s' '[{"id":"b1","product":"widget","title":"one","rank":1,"status":"building"},{"id":"b2","product":"widget","title":"two","rank":2,"status":"proposed"},{"id":"b3","product":"widget","title":"three","rank":3,"status":"accepted"}]'
  exit 0
fi
printf '[]'
SH
  touch "$T/bin/backlog-fails"
  ask() { out="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/shell?ws=alpha")"; }
  j() { printf '%s' "$out" | jq -r "$@"; }
  ask; sleep 1; ask
  assert_eq "$(j '.counts.backlog')" null || { echo "a backlog never read counted as $(j '.counts.backlog')"; _da_down; return 1; }
  rm -f "$T/bin/backlog-fails"
  for i in $(seq 1 20); do ask; [ "$(j '.counts.backlog')" != null ] && break; sleep 0.3; done
  assert_eq "$(j '.counts.backlog')" 2 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(j -c '[.box.load, .box.ram_pct, .box.sandboxes, .box.spend_usd] | map(type)')" '["number","number","number","number"]' \
    || { echo "$out"; _da_down; return 1; }
  touch "$T/bin/backlog-fails"
  for i in $(seq 1 20); do sleep 0.4; ask; [ "$(j '.ages.backlog')" != null ] && break; done
  assert_eq "$(j '.counts.backlog')" 2 || { echo "a backlog read once counted as $(j '.counts.backlog') once stale: $out"; _da_down; return 1; }
  assert_eq "$(j '.ages.backlog | type')" number || { echo "$out"; _da_down; return 1; }
  _da_down
}

# The Runs count is the runs not done, read through `cel pipeline run list`
# as the Runs screen reads them; a workspace whose runs could not be read yet
# is null, never 0.
test_dash_app_shell_feed_runs_count_is_the_runs_not_done_and_null_when_unread() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local out i
  printf 'name: alpha\nproducts:\n  - {name: widget}\n' > "$T/alpha/workspace.yaml"
  cat > "$T/bin/cel" <<'SH'
#!/usr/bin/env bash
case "$1 $2 $3" in
  "pipeline run list")
    [ -f "${0%/*}/runs-fail" ] && exit 2
    printf '%s' '[{"product":"widget","id":"r1","status":"running"},{"product":"widget","id":"r2","status":"waiting"},{"product":"widget","id":"r3","status":"done"}]'
    exit 0 ;;
  "pipeline validate --json") printf '[]'; exit 0 ;;
esac
printf '[]'
SH
  touch "$T/bin/runs-fail"
  ask() { out="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/shell?ws=alpha")"; }
  j() { printf '%s' "$out" | jq -r "$@"; }
  ask; sleep 1; ask
  assert_eq "$(j '.counts.runs')" null || { echo "unread runs counted as $(j '.counts.runs')"; _da_down; return 1; }
  rm -f "$T/bin/runs-fail"
  for i in $(seq 1 20); do sleep 0.4; ask; [ "$(j '.counts.runs')" != null ] && break; done
  assert_eq "$(j '.counts.runs')" 2 || { echo "$out"; _da_down; return 1; }
  _da_down
}

# The Risk count is the risk checks waiting for the owner's answer: the open
# decision cards the checkpoint files for its labels (group key
# checkpoint-labels:<product>, tools/checkpoint/labels.py), from the decisions
# feed the Inbox reads. Any other card is not one, and an unread feed is null.
# tools/dash/shell.mjs is asked as the server asks it, with the v2 handler's
# decisions answer in hand (the feed's own read through cel is
# tests/dash-decide.test.sh's).
test_dash_app_shell_feed_risk_count_is_the_risk_checks_waiting_for_an_answer() {
  local out
  out="$(node --input-type=module -e "
    import { createShell } from '$CEL_ROOT/tools/dash/shell.mjs';
    const card = (id, group_key) => ({ id, kind: 'decision', workspace: 'alpha', title: id, ...(group_key ? { group_key } : {}) });
    const feeds = {
      read: { items: [card('a', 'checkpoint-labels:widget'), card('b', 'checkpoint-labels:gadget'), card('c'), card('d', 'release-train')], loading: [], unavailable: [] },
      unread: { items: null, loading: [], unavailable: ['decisions'] },
    };
    const counts = [];
    for (const name of ['read', 'unread']) {
      const v2 = async (req, res) => {
        const body = req.url.startsWith('/api/v2/decisions') ? feeds[name] : { runs: [], items: [], loading: [], unavailable: [] };
        res.writeHead(200).end(JSON.stringify(body));
      };
      let text = '';
      await createShell({ v2 }).handle({ method: 'GET', url: '/api/v2/shell?ws=alpha' }, { writeHead() { return this; }, end(t) { text = t; return this; } });
      counts.push(JSON.parse(text).counts.risk);
    }
    console.log(JSON.stringify(counts));
  " 2>&1)"
  assert_eq "$out" "[2,null]"
}

# Under All the rail counts every workspace, as the pages under All do: the
# shell asks each feed for ws=all. A feed asked with no ws is the dashboard's
# own workspace only, so the Risk count once said 2 over a page listing 3.
test_dash_app_shell_feed_under_all_counts_every_workspace() {
  local out
  out="$(node --input-type=module -e "
    import { createShell } from '$CEL_ROOT/tools/dash/shell.mjs';
    const card = (id, workspace) => ({ id, kind: 'decision', workspace, title: id, group_key: 'checkpoint-labels:widget' });
    const asked = [];
    const v2 = async (req, res) => {
      asked.push(req.url);
      const all = new URL(req.url, 'http://x').searchParams.get('ws') === 'all';
      const items = all ? [card('a', 'alpha'), card('b', 'beta')] : [card('a', 'alpha')];
      const body = req.url.startsWith('/api/v2/decisions') ? { items, loading: [], unavailable: [] } : { runs: [], items: [], loading: [], unavailable: [] };
      res.writeHead(200).end(JSON.stringify(body));
    };
    let text = '';
    await createShell({ v2 }).handle({ method: 'GET', url: '/api/v2/shell?ws=all' }, { writeHead() { return this; }, end(t) { text = t; return this; } });
    console.log(JSON.stringify({ risk: JSON.parse(text).counts.risk, asked: asked.sort() }));
  " 2>&1)"
  assert_eq "$out" '{"risk":2,"asked":["/api/v2/backlog?ws=all","/api/v2/decisions?ws=all","/api/v2/runs?ws=all"]}'
}

# THE RUNS SCREEN'S FEEDS, on runs made through the real `cel pipeline`
# (tests/lib/pipeline-sample-run.sh) and read back through it by the real
# server: each run where the CLI says it is, a halted run's card, and a run
# or workspace that is not there refused, never drawn as no runs. A step's
# terminal is its agent's in THE RUN'S workspace: Herdr (a stub here) holds a
# widget-orch standing in another workspace, listed first, and the run's own.
test_dash_app_runs_feed_reads_real_runs_through_cel() {
  export CEL_DASH_AGENTS_TTL_MS=300  # the test swaps the roster stub; presence is read on this short pace
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  mkdir -p "$T/bin" "$T/other/repos/widget" "$SAMPLE_WS/repos/widget"
  _da_roster() { # <row>... : Herdr's agents, each <pane>=<cwd>, all named widget-orch
    local r rows=()
    for r in "$@"; do rows+=("$(jq -cn --arg p "${r%%=*}" --arg c "${r#*=}" '{name: "widget-orch", agent: "omp", agent_status: "working", cwd: $c, pane_id: $p, workspace_id: "w1"}')"); done
    jq -cn '{result: {agents: $ARGS.positional | map(fromjson)}}' --args "${rows[@]}" >"$T/roster.json"
  }
  _da_roster "w2:p1=$T/other/repos/widget" "w1:p1=$SAMPLE_WS/repos/widget"
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  'agent list') cat "$T/roster.json" ;;
  'workspace list') printf '{"result":{"workspaces":[]}}\n' ;;
  'pane read') if [ "\$3" = w1:p1 ]; then echo "the sample run's review"; else echo "another workspace's widget"; fi ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  trap '_da_down' EXIT
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  local i body
  for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/runs?ws=sample")"
    [ "$(jq '.runs | length' <<<"$body")" = 4 ] && break; sleep 0.5
  done
  [ "$(jq '.runs | length' <<<"$body")" = 4 ] || { echo "runs feed: $body"; _da_down; return 1; }
  # live runs (running, waiting, halted) before the finished one
  assert_eq "$(jq -c '[.runs[:3][] | "\(.id):\(.status)"] | sort' <<<"$body")" \
    "$(jq -cn --arg h "$SAMPLE_HALTED" --arg l "$SAMPLE_LIVE" --arg w "$SAMPLE_WAITING" '["\($h):halted", "\($l):running", "\($w):waiting"] | sort')"
  assert_eq "$(jq -r '.runs[3] | "\(.id):\(.status)"' <<<"$body")" "$SAMPLE_DONE:done"
  assert_eq "$(jq -c '[.products[] | "\(.name):\(.pipeline)"], .unavailable' <<<"$body" | tr -d '\n')" '["widget:valid"][]'
  # the waiting run names the card it waits on, the one `cel pipeline` gives
  assert_eq "$(jq -r ".runs[] | select(.id == \"$SAMPLE_WAITING\") | .card" <<<"$body")" "$(_sample_card "$SAMPLE_WAITING")"
  # each row carries its steps' states, who started it, its budget and its active time, read from the same `run list`
  assert_eq "$(jq -c '[.runs[] | ((.steps | length) > 0) and (.start | length > 0) and (.budget_usd != null) and (.active_secs != null)] | unique' <<<"$body")" '[true]'
  assert_eq "$(jq -c ".runs[] | select(.id == \"$SAMPLE_LIVE\") | .steps" <<<"$body")" '["returned","returned","running","pending","pending","pending"]'
  body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/run?ws=sample&product=widget&id=$SAMPLE_LIVE")"
  assert_eq "$(jq -c '[.status, .at, ([.steps[] | "\(.id):\(.state)"] | join(" "))]' <<<"$body")" \
    '["running","review","intake:returned implement:returned review:running qa:pending checkpoint:pending land:pending"]'
  assert_eq "$(jq -r '.steps[] | select(.id == "review") | .agent' <<<"$body")" widget-orch
  assert_eq "$(jq -r '.steps[] | select(.id == "review") | [.takes[] | select(.name == "head") | .from] | .[0]' <<<"$body")" implement
  body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/run?ws=sample&product=widget&id=$SAMPLE_HALTED")"
  assert_eq "$(jq -r .status <<<"$body")" halted
  assert_eq "$(jq -r .halt_card <<<"$body")" "$(_sample_card "$SAMPLE_HALTED")"
  # the review step's terminal: the run's own widget-orch, never the other
  # workspace's listed before it; with only that one, none is shown
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=sample&product=widget&id=$SAMPLE_LIVE&step=review"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.text // empty' <<<"$body")" != "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.agent, .backend, .text, .open.command]' <<<"$body")" '["widget-orch","herdr","the sample run'"'"'s review","herdr pane focus w1:p1"]'
  _da_roster "w2:p1=$T/other/repos/widget"
  for i in $(seq 1 60); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.text // empty' <<<"$body")" = "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.agent, .text, .note, .open]' <<<"$body")" '["widget-orch",null,"widget-orch is not running on this box now.",null]'
  # a run that is not there, and a workspace that is not this box's
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/run?ws=sample&product=widget&id=261208-000000-ffff")" "404"
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/runs?ws=nope")" "400"
  _da_down
}

# A CEL THAT REFUSES TO READ THE RUNS (its runtime and checkout differ) through the real server: the
# refusal is named once, in one sentence, when every unavailable workspace was refused for that reason; the
# dashboard's own workspace, when its config has no name, is named by its folder, never "undefined".
test_dash_app_runs_feed_names_a_cel_refusal_once_and_never_undefined() {
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  mkdir -p "$T/bin" "$T/alpha" "$T/beta" "$T/own"
  printf '#!/usr/bin/env bash\necho "mise WARN: something unrelated" >&2\necho "cel: runtime is 1a2b3c4d5e6f, checkout is 9f8e7d6c5b4a - cel update has not finished; retry once it has (cel update)" >&2\nexit 1\n' >"$T/bin/cel"
  chmod +x "$T/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s"}\n  beta: {path: "%s"}\n' "$T/alpha" "$T/beta" >"$T/registry.yaml"
  printf 'name: alpha\n' >"$T/alpha/workspace.yaml"
  printf 'name: beta\n' >"$T/beta/workspace.yaml"
  printf 'name: own\n' >"$T/own/workspace.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  # the config names no workspace: the dashboard's own folder is listed as "own", never as an unnamed entry
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.log" \
    "{\"wsdir\":\"$T/own\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" "$T/bin:$PATH" || return 1
  local i body
  for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/runs?ws=all")"
    [ "$(jq '.unavailable | length' <<<"$body")" = 3 ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '.workspaces' <<<"$body")" '["own","alpha","beta"]' || { _da_down; return 1; }
  assert_eq "$(jq -c '.unavailable' <<<"$body")" '["runs:own","runs:alpha","runs:beta"]' || { _da_down; return 1; }
  assert_eq "$(jq -r '.refusal' <<<"$body")" "cel needs updating: runtime is 1a2b3c4d5e6f, checkout is 9f8e7d6c5b4a. Run cel update." || { _da_down; return 1; }
  _da_down
}

# THE SHARED AGENTS PANEL'S FEED, through the real server and a stand-in
# `cel shared list --json`: the box's agents as cel gives them, whatever the
# page's workspace; a box file that is not valid, and a cel that gives no
# answer, each said in cel's words - never drawn as no shared agents. A step
# a shared agent owns has no terminal of its own until its job is launched,
# and its note says so (not "a recurring job").
test_dash_app_shared_feed_reads_cel_shared_list_and_says_what_failed() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local d="$T/bin" body i
  jq '{file, agents}' "$CEL_ROOT/tests/fixtures/dash-v2/shared.json" > "$d/shared.json"
  printf '%s\n' '{"file":"/box/agents.yaml","agents":[],"error":"the box'"'"'s shared agents file (/box/agents.yaml) agents[0].kind: \"judge\" is not reviewer or qa - see cel shared validate"}' > "$d/invalid.json"
  jq -n '{product: "widget", id: "261211-100200-a1b2", status: "running", at: "review", log: [], steps: [
    {id: "review", kind: "agent", lifespan: "long-lived", owner: "shared:reviewer", state: "queued", agent: "widget-pr-7-review"},
    {id: "qa", kind: "agent", lifespan: "long-lived", owner: "shared:qa", state: "pending", agent: null}]}' > "$d/run.json"
  cat > "$d/cel" <<'SH'
#!/usr/bin/env bash
d="${0%/*}"
case "$1 $2 $3" in
  'shared list --json')
    case "$(cat "$d/mode" 2>/dev/null)" in
      invalid) cat "$d/invalid.json"; exit 1 ;;
      none) echo "cel shared list: the box's records could not be read" >&2; exit 1 ;;
      *) cat "$d/shared.json" ;;
    esac ;;
  'pipeline run show') cat "$d/run.json" ;;
  *) printf '[]' ;;
esac
SH
  ask() { body="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/shared${1:-}")"; }
  ask '?ws=alpha'
  assert_eq "$(jq -c '[[.agents[] | "\(.name):\(.state)"], (.agents[0].jobs | map(.run)), [.agents[0].queue[] | "\(.product):\(.waiting)"], .error, .loading]' <<<"$body")" \
    '[["reviewer:taking jobs","qa:stopped by the owner at 2026-12-08T09:45:00+00:00 (\"box work\")"],["261208-094000-b7c8"],["widget:2","gadget:1"],null,[]]' || { _da_down; return 1; }
  echo invalid > "$d/mode"
  for i in $(seq 1 20); do sleep 0.4; ask; [ "$(jq -r '.error // empty' <<<"$body")" != "" ] && break; done
  assert_eq "$(jq -c '[.agents, .error]' <<<"$body")" \
    '[[],"the box'"'"'s shared agents file (/box/agents.yaml) agents[0].kind: \"judge\" is not reviewer or qa - see cel shared validate"]' || { _da_down; return 1; }
  echo none > "$d/mode"
  for i in $(seq 1 20); do sleep 0.4; ask; [ "$(jq -r '.error' <<<"$body")" = "the box's records could not be read" ] && break; done
  assert_eq "$(jq -c '[.agents, .error]' <<<"$body")" '[[],"the box'"'"'s records could not be read"]' || { _da_down; return 1; }
  # a shared step's terminal: queued, its job's session is not made yet; not
  # queued yet, a session is made for each job
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=alpha&product=widget&id=261211-100200-a1b2&step"
  assert_eq "$(curl -sf -m 20 "$pane=review" | jq -r .note)" \
    "review is queued for shared:reviewer: its job's session is made when the box's dispatcher launches the job."
  assert_eq "$(curl -sf -m 20 "$pane=qa" | jq -r .note)" \
    "Its owner is the shared agent shared:qa: a session is made for each of its jobs, once the step's job is queued and launched."
  _da_down
}

# A FAILED STEP'S OUTPUT IS REDACTED IN THE STEPS PANE: `cel pipeline run output` gives the last lines a failed step's last
# round wrote, on stdout and on stderr; a secret-looking token in either comes back masked, and the raw token appears nowhere in
# the pane's answer. The tokens are built here, so no token-shaped literal is in the repo.
test_dash_app_failed_step_output_is_redacted_in_the_steps_pane() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local d="$T/bin" body i out_tok err_tok id=261219-100000-f00d
  out_tok="sk-$(printf 'o%.0s' {1..24})"
  err_tok="ghp_$(printf 'e%.0s' {1..36})"
  jq -n --arg id "$id" '{product: "widget", id: $id, status: "halted", at: "build", log: [], steps: [
    {id: "build", kind: "script", run: "make widget", lifespan: "one-time", state: "failed", agent: null}]}' > "$d/run.json"
  jq -n --arg id "$id" --arg o "building widget"$'\n'"sent $out_tok" --arg e "push: auth as $err_tok" \
    '{product: "widget", id: $id, step: "build", round: 1, stdout: $o, stderr: $e}' > "$d/output.json"
  cat > "$d/cel" <<'SH'
#!/usr/bin/env bash
d="${0%/*}"
case "$1 $2 $3" in
  'pipeline run show') cat "$d/run.json" ;;
  'pipeline run output') cat "$d/output.json" ;;
  *) printf '[]' ;;
esac
SH
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=alpha&product=widget&id=$id&step=build"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.text // empty' <<<"$body")" != "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.step, .round, .text]' <<<"$body")" \
    '["build",null,"building widget\nsent [redacted]\npush: auth as [redacted]"]' || { _da_down; return 1; }
  assert_eq "$(grep -cF -e "$out_tok" -e "$err_tok" <<<"$body")" 0 || { _da_down; return 1; }
  _da_down
}

# A FAILED AGENT STEP WRITES NO OUTPUT FILE: its pane says so and shows its terminal, if its agent is on the box; the output is read only for a script step
test_dash_app_a_failed_agent_step_says_it_keeps_no_output_file() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local d="$T/bin" body i id=261219-100000-f00d
  jq -n --arg id "$id" '{product: "widget", id: $id, status: "halted", at: "review", log: [], steps: [
    {id: "review", kind: "agent", lifespan: "long-lived", owner: "widget-orch", state: "failed", agent: "widget-orch"}]}' > "$d/run.json"
  cat > "$d/cel" <<'SH'
#!/usr/bin/env bash
d="${0%/*}"
case "$1 $2 $3" in
  'pipeline run show') cat "$d/run.json" ;;
  'pipeline run output') echo "the output of an agent step must not be read" >&2; exit 1 ;;
  *) printf '[]' ;;
esac
SH
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=alpha&product=widget&id=$id&step=review"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.note // empty' <<<"$body")" != "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.step, .note, (.output_note | startswith("An agent step keeps no output file")), .text]' <<<"$body")" \
    '["review","widget-orch is not running on this box now.",true,null]' || { _da_down; return 1; }
  _da_down
}

# A REFUSED OR FAILED OUTPUT READ SAYS WHY: a script step whose output cel refuses names cel's reason, not "wrote no output"
test_dash_app_a_refused_output_read_says_why_there_is_no_output() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local d="$T/bin" body i id=261219-100000-f00d
  jq -n --arg id "$id" '{product: "widget", id: $id, status: "halted", at: "build", log: [], steps: [
    {id: "build", kind: "script", run: "make widget", lifespan: "one-time", state: "failed", agent: null}]}' > "$d/run.json"
  cat > "$d/cel" <<'SH'
#!/usr/bin/env bash
d="${0%/*}"
case "$1 $2 $3" in
  'pipeline run show') cat "$d/run.json" ;;
  'pipeline run output') printf '%s\n' '{"product":"widget","id":"261219-100000-f00d","step":"build","refused":"cel pipeline run output: the output of the run is for the owner only, and this is an agent (widget-orch) - nothing read"}'; exit 1 ;;
  *) printf '[]' ;;
esac
SH
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=alpha&product=widget&id=$id&step=build"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.note // empty' <<<"$body")" != "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -r .note <<<"$body")" \
    "cel pipeline run output: the output of the run is for the owner only, and this is an agent (widget-orch) - nothing read" || { _da_down; return 1; }
  _da_down
}

# THE PIPELINES SCREEN'S FEEDS AND ITS SAVE, through the real `cel pipeline`
# and the real server, on the sample workspace (widget has a file, gadget
# none): the file as cel reads it, a draft's problems in validate's very
# words, a save refused without the page's token, while invalid, and when
# the dashboard is an agent's - and a valid one written.
_da_pl_post() { # <path> <json body> [token] -> status; the body in $T/body
  curl -s -m 30 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' \
    ${3:+-H "x-cel-csrf: $3"} --data-binary "$2" "http://127.0.0.1:$DASH_PORT$1"
}
test_dash_app_pipelines_read_check_and_save_through_cel() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local F="$SAMPLE_WS/.cel/pipelines/widget.yaml" good body tok want draft i
  good="$(cat "$F")"
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/pipelines?ws=sample")"
    [ "$(jq -r '.loading | length' <<<"$body")" = 0 ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.products[] | "\(.name):\(.pipeline)"]' <<<"$body")" '["widget:valid","gadget:none"]' || { _da_down; return 1; }
  # widget's file as cel reads it: the text as written, the steps as validate reads them
  body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/pipeline?ws=sample&product=widget")"
  assert_eq "$(jq -r .text <<<"$body")" "$good" || { _da_down; return 1; }
  assert_eq "$(jq -c '[.valid, .problems, [.pipeline.steps[].id], .example]' <<<"$body")" \
    "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline validate widget --json | jq -c '[.[0].valid, .[0].problems, [.[0].pipeline.steps[].id], null]')" || { _da_down; return 1; }
  # gadget has none: Celestial's documented example, read by cel
  body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/pipeline?ws=sample&product=gadget")"
  assert_eq "$(jq -c '[.text, (.example.pipeline.steps | map(.id)), (.example.text | split("\n") | index("pipeline: celestial") != null)]' <<<"$body")" \
    '[null,["intake","implement","review","qa","checkpoint","land"],true]' || { _da_down; return 1; }
  # a draft with an unknown key: the same lines `cel pipeline validate` prints for it in that file
  draft="$(sed 's/^    run: cel pr land {pr}$/&\n    colour: blue/' "$F")"
  printf '%s\n' "$draft" >"$F"
  want="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline validate widget 2>&1 | grep -v ': not valid - ')" || true
  printf '%s\n' "$good" >"$F"
  [ -n "$want" ] || { echo "validate found nothing wrong with the draft"; _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/pipeline/check "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 409 || { _da_down; return 1; }
  assert_eq "$(jq -r --arg f "$F" '.problems[] | "\($f): \(.field): \(.reason)"' "$T/body")" "$want" || { _da_down; return 1; }
  # save: refused without the page's token, and while invalid; the file as it was
  assert_eq "$(_da_pl_post /api/v2/pipeline/save "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')")" 403 || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/pipeline/save "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 409 || { _da_down; return 1; }
  assert_eq "$(cat "$F")" "$good" || { _da_down; return 1; }
  # a valid one is written whole, and the feeds read it back
  draft="$(sed 's/budget_usd: 6/budget_usd: 7/' "$F")"
  assert_eq "$(_da_pl_post /api/v2/pipeline/save "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.saved, .valid]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(cat "$F")" "$draft" || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/pipeline?ws=sample&product=widget" | jq -c '.pipeline.limits.budget_usd == 7')" true || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # a dashboard an agent started saves nothing: cel refuses its agent
  printf '%s\n' "$good" >"$F"
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/pipeline/save "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "widget's pipeline is the owner's to save, and this is an agent (widget-orch) - nothing written" || { _da_down; return 1; }
  assert_eq "$(cat "$F")" "$good" || { _da_down; return 1; }
  # it may still check one
  assert_eq "$(_da_pl_post /api/v2/pipeline/check "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 200 || { _da_down; return 1; }
  _da_down
}

# START RUN, through the real `cel pipeline run start` and the real server,
# on the sample workspace: the owner's dashboard makes the owner's ask a run
# of widget at its first step, started and written by owner; refused without
# the page's token, for a product with no pipeline file, and when the
# dashboard is an agent's - no run made for any of them.
test_dash_app_pipelines_start_run_through_cel() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local R="$SAMPLE_WS/.cel/runs/widget" ask tok before id i
  ask='{"ws": "sample", "product": "widget", "request": "Export the audit log"}'
  before="$(ls "$R")"
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  # refused without the page's token, and for a product with no file
  assert_eq "$(_da_pl_post /api/v2/pipeline/start "$ask")" 403 || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/pipeline/start '{"ws": "sample", "product": "gadget", "request": "Export the audit log"}' "$tok")" 403 || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "cel pipeline run start: gadget has no pipeline file" || { _da_down; return 1; }
  assert_eq "$(ls "$R")" "$before" || { _da_down; return 1; }
  # the owner's dashboard: a run at widget's first step, his
  assert_eq "$(_da_pl_post /api/v2/pipeline/start "$ask" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  id="$(jq -r .id "$T/body")"
  assert_eq "$(jq -c '[.ws, .product, .at]' "$T/body")" '["sample","widget","intake"]' || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id" --json | jq -c '[.status, .at, .start, .created_by, .input.request]')" \
    '["new","intake","owner","owner","Export the audit log"]' || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # a dashboard an agent started starts nothing: cel refuses its agent
  before="$(ls "$R")"
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/pipeline/start "$ask" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "starting a run of widget from an ask is the owner's, and this is an agent (widget-orch) - no run started" || { _da_down; return 1; }
  assert_eq "$(ls "$R")" "$before" || { _da_down; return 1; }
  _da_down
}

# STOP RUN, through the real `cel pipeline run stop` and the real server, on the sample workspace: the owner's dashboard
# ends a run - its record says so (a stopped event by owner, via the dashboard) and the run is done; refused without the
# page's token, and when the dashboard is an agent's the run goes on, nothing written.
test_dash_app_run_stop_through_cel() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local id id2 tok i stop
  id="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run start widget --request 'Export the audit log' --json | jq -r .id)" || { _da_down; return 1; }
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  stop="$(jq -nc --arg id "$id" '{ws: "sample", product: "widget", id: $id}')"
  # refused without the page's token: the run stays as it was
  assert_eq "$(_da_pl_post /api/v2/run/stop "$stop")" 403 || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id" --json | jq -r .status)" new || { _da_down; return 1; }
  # the owner's dashboard ends it: done, its record says so, by owner, via the dashboard, with no card
  assert_eq "$(_da_pl_post /api/v2/run/stop "$stop" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(jq -r .said "$T/body")" "the owner ended widget run $id" || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id" --json | jq -r '[.status, ([.log[] | select(.event == "stopped") | "\(.by)/\(.via)/\(.card)"] | join(","))] | join(" ")')" \
    "done owner/dashboard/" || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # a dashboard an agent started stops nothing: cel refuses its agent, and the run goes on
  id2="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run start widget --request 'Add a widget' --json | jq -r .id)" || { _da_down; return 1; }
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/run/stop "$(jq -nc --arg id2 "$id2" '{ws: "sample", product: "widget", id: $id2}')" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "stopping widget run $id2 is the owner's, and this is an agent (widget-orch) - nothing stopped" || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id2" --json | jq -r .status)" new || { _da_down; return 1; }
  _da_down
}

# LAND ALL APPROVED, through the real server and a stand-in cel (CEL_DASH_CEL): the page's token is needed, the owner's
# dashboard lands each PR once, in turn, through `cel pr land <repo>#<n> --workspace <ws>` and reports cel's words; a
# dashboard an agent started lands nothing, and a PR naming an unknown workspace is refused before anything runs. The
# POST starts the landing and answers at once; the run is read with a GET.
_da_land_post() { # <json body> [token] -> status; the body in $T/body
  curl -s -m 30 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' \
    ${2:+-H "x-cel-csrf: $2"} --data-binary "$1" "http://127.0.0.1:$DASH_PORT/api/actions/land-all"
}
_da_land_get() { curl -s -m 10 -o "$T/body" -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/actions/land-all"; }
_da_land_until() { # <jq test on the run's GET answer> - read until it holds (30 s); the answer in $T/body
  local i; for i in $(seq 1 150); do
    _da_land_get >/dev/null; jq -e "$1" "$T/body" >/dev/null 2>&1 && return 0; sleep 0.2
  done
  echo "the run never came to $1: $(cat "$T/body")"; return 1
}
test_dash_app_land_all_is_csrf_guarded_owner_only_and_lands_through_cel() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local log="$T/landed.log" body tok i
  # the dashboard sends all of its cel calls through this stand-in: only a land is recorded and answered, in the
  # shape `cel pr land` really has - its result line, then the reviewer's retirement line after a landing, and on
  # a Forgejo repo over plain http a token notice on stderr on every call; widget#9 is refused. Every other call is
  # the real cel's.
  cat >"$T/cel-standin" <<EOF
#!/usr/bin/env bash
if [ "\$1" = pr ] && [ "\$2" = land ]; then
  echo "\$*" >>"$log"
  echo "forge: token sent unencrypted to forgejo.internal - plain http is declared for this repo" >&2
  if [ "\$3" = 'widget#9' ]; then
    echo "  ✗ cel pr land: #9 is not approved (review decision=none, recorded verdict=changes)" >&2
    exit 1
  fi
  echo "  ✓ landed \$3 on sample/widget (approved via verdict by widget-pr-review)"
  echo "  ✓ retired the Rex reviewer for \$3 (pane 3); native evidence and checkout kept"
  exit 0
fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$T/cel-standin"
  body='{"prs":[{"ws":"sample","repo":"widget","number":7},{"ws":"sample","repo":"widget","number":9},{"ws":"sample","repo":"widget","number":7}]}'
  CEL_DASH_CEL="$T/cel-standin" _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  # refused without the page's token, and nothing lands
  assert_eq "$(_da_land_post "$body")" 403 || { _da_down; return 1; }
  [ ! -e "$log" ] || { echo "a PR landed without the token"; _da_down; return 1; }
  # the owner's dashboard: each PR once, in turn, through cel pr land, with cel's words for each
  assert_eq "$(_da_land_post "$body" "$tok")" 202 || { cat "$T/body"; _da_down; return 1; }
  _da_land_until '.run.done' || { _da_down; return 1; }
  assert_eq "$(jq -c '.run.prs | map([.ref, .state, .said])' "$T/body")" '[["widget#7","landed","landed widget#7 on sample/widget (approved via verdict by widget-pr-review)"],["widget#9","refused","#9 is not approved (review decision=none, recorded verdict=changes)"]]' || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(cat "$log")" "$(printf 'pr land widget#7 --workspace sample\npr land widget#9 --workspace sample')" || { _da_down; return 1; }
  # a PR in a workspace the box does not know is refused before any land
  assert_eq "$(_da_land_post '{"prs":[{"ws":"nowhere","repo":"widget","number":3}]}' "$tok")" 400 || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "unknown workspace 'nowhere'" || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # a dashboard an agent started lands nothing: landing is the owner's act from his own dashboard
  rm -f "$log"
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch CEL_DASH_CEL="$T/cel-standin" _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_land_post "$body" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "land all approved is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing landed" || { _da_down; return 1; }
  [ ! -e "$log" ] || { echo "an agent's dashboard landed a PR"; _da_down; return 1; }
  _da_down
}

# AN AGENT'S DASHBOARD IS KNOWN BY ITS LAUNCH, by the rule `cel decide` and cel_agent_marked apply (lib/identity.sh):
# CEL_ROLE or CEL_ROLE_FILE in the dashboard's own environment, else any of CEL_ROLE, CEL_ROLE_FILE, CEL_INBOX_ME in a
# process above it. So an agent that sheds its own marks before starting one is still refused, and the owner who names
# his reader with CEL_INBOX_ME is not. Under the suite the ancestry is a launch fixture (CEL_PROC_DIR), entered at the
# dashboard's real parent.
_da_proc_entry() { # <proc dir> <pid> <its parent's pid> <environ entry>...
  local dir="$1/$2" ppid="$3"; shift 3
  mkdir -p "$dir"
  printf '%s\0' "$@" >"$dir/environ"
  printf '%s (bash) S %s %s %s 0 -1\n' "$(basename "$dir")" "$ppid" "$ppid" "$ppid" >"$dir/stat"
}
_da_parent_of() { # <pid> -> its parent's pid
  local st; read -r st <"/proc/$1/stat"; st="${st##*) }"; st="${st#* }"; printf '%s' "${st%% *}"
}
_da_land_dash() { # <log>: the sample dashboard with the stand-in cel; DASH_PORT, DASH_PID, and its token in $tok
  CEL_DASH_CEL="$T/cel-standin" _dash_launch "$1" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  local i; for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
test_dash_app_land_all_refuses_an_agents_dashboard_by_its_launch_and_admits_the_owners_named_reader() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local log="$T/landed.log" P="$T/proc" body tok ppid
  cat >"$T/cel-standin" <<EOF
#!/usr/bin/env bash
if [ "\$1" = pr ] && [ "\$2" = land ]; then
  echo "\$*" >>"$log"
  echo "  ✓ landed \$3 on sample/widget (approved via verdict by widget-pr-review)"
  exit 0
fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$T/cel-standin"
  body='{"prs":[{"ws":"sample","repo":"widget","number":7}]}'
  # the owner's dashboard naming his reader: CEL_INBOX_ME in its own environment, nothing above it marked - it lands
  CEL_INBOX_ME=owner CEL_PROC_DIR="$P" _da_land_dash "$T/owner-dash.log" || { _da_down; return 1; }
  ppid="$(_da_parent_of "$DASH_PID")"
  _da_proc_entry "$P" "$ppid" 1 HOME=/home/owner SHELL=/bin/zsh
  assert_eq "$(_da_land_post "$body" "$tok")" 202 || { cat "$T/body"; _da_down; return 1; }
  _da_land_until '.run.done' || { _da_down; return 1; }
  assert_eq "$(cat "$log" 2>/dev/null)" "pr land widget#7 --workspace sample" || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # an agent that shed its own marks before starting the dashboard: its launch, the parent, carries CEL_ROLE
  rm -rf "$P" "$log"
  CEL_PROC_DIR="$P" _da_land_dash "$T/shed-dash.log" || { _da_down; return 1; }
  ppid="$(_da_parent_of "$DASH_PID")"
  _da_proc_entry "$P" "$ppid" 1 CEL_ROLE=solo CEL_PRODUCT=widget
  assert_eq "$(_da_land_post "$body" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "land all approved is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing landed" || { _da_down; return 1; }
  [ ! -e "$log" ] || { echo "a dashboard under an agent's launch landed a PR"; _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # the mark two processes up, past an unmarked shell: CEL_INBOX_ME on a launch above is a mark
  rm -rf "$P"
  CEL_PROC_DIR="$P" _da_land_dash "$T/deep-dash.log" || { _da_down; return 1; }
  ppid="$(_da_parent_of "$DASH_PID")"
  _da_proc_entry "$P" "$ppid" 4242 HOME=/home/owner
  _da_proc_entry "$P" 4242 1 CEL_INBOX_ME=widget-orch
  assert_eq "$(_da_land_post "$body" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "this dashboard is an agent's (CEL_INBOX_ME=widget-orch) - nothing landed" || { _da_down; return 1; }
  [ ! -e "$log" ] || { echo "a dashboard under an agent's launch landed a PR"; _da_down; return 1; }
  _da_down
}

# LAND ALL LANDS ON THE SERVER, ONE PR AT A TIME, AND KEEPS WHAT IT DID: the POST that starts it answers at once and its
# connection is gone; the landing goes on, each PR's result read by a later GET as it comes; a second Land all while one
# runs is refused and starts nothing; once done, a GET still says what landed and what did not.
test_dash_app_land_all_lands_on_the_server_one_at_a_time_and_keeps_its_state_past_the_connection() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local log="$T/landed.log" body tok
  # widget#7 lands at once; widget#9 is held until the test says go, then refused as cel refuses it
  cat >"$T/cel-standin" <<EOF
#!/usr/bin/env bash
if [ "\$1" = pr ] && [ "\$2" = land ]; then
  echo "\$*" >>"$log"
  if [ "\$3" = 'widget#9' ]; then
    for i in \$(seq 1 150); do [ -e "$T/go" ] && break; sleep 0.2; done
    echo "  ✗ cel pr land: #9 is not approved (review decision=none, recorded verdict=changes)" >&2
    exit 1
  fi
  echo "  ✓ landed \$3 on sample/widget (approved via verdict by widget-pr-review)"
  echo "  ✓ retired the Rex reviewer for \$3 (pane 3); native evidence and checkout kept"
  exit 0
fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$T/cel-standin"
  _da_land_dash "$T/dash.log" || { _da_down; return 1; }
  # nothing has run since the dashboard started
  assert_eq "$(_da_land_get)" 200 || { _da_down; return 1; }
  assert_eq "$(jq -c .run "$T/body")" null || { _da_down; return 1; }
  # the POST answers at once with the run it started, and its connection closes
  body='{"prs":[{"ws":"sample","repo":"widget","number":7},{"ws":"sample","repo":"widget","number":9}]}'
  assert_eq "$(_da_land_post "$body" "$tok")" 202 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.run.done, (.run.prs | map(.ref))]' "$T/body")" '[false,["widget#7","widget#9"]]' || { _da_down; return 1; }
  # read again over a new connection: widget#7's result as it came, widget#9 landing now
  _da_land_until '.run.prs[1].state == "landing"' || { _da_down; return 1; }
  assert_eq "$(jq -c '[.run.done, (.run.prs | map([.ref, .state, .said]))]' "$T/body")" \
    '[false,[["widget#7","landed","landed widget#7 on sample/widget (approved via verdict by widget-pr-review)"],["widget#9","landing",""]]]' || { _da_down; return 1; }
  # a second Land all while one runs: refused, nothing started
  assert_eq "$(_da_land_post '{"prs":[{"ws":"sample","repo":"widget","number":11}]}' "$tok")" 409 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "a Land all approved is already landing (1 of 2 done, started " || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "- it goes on, and nothing new started" || { _da_down; return 1; }
  touch "$T/go"
  _da_land_until '.run.done' || { _da_down; return 1; }
  assert_eq "$(jq -c '.run.prs | map([.ref, .state, .said])' "$T/body")" \
    '[["widget#7","landed","landed widget#7 on sample/widget (approved via verdict by widget-pr-review)"],["widget#9","refused","#9 is not approved (review decision=none, recorded verdict=changes)"]]' || { _da_down; return 1; }
  assert_eq "$(jq -r '.run.finished | type' "$T/body")" string || { _da_down; return 1; }
  assert_eq "$(cat "$log")" "$(printf 'pr land widget#7 --workspace sample\npr land widget#9 --workspace sample')" || { _da_down; return 1; }
  _da_down
}

# THE ACCOUNTS SCREEN'S FEED, SAVE AND APPLY, through the real server and a
# stand-in cel (tests/lib/accounts-cel-standin.mjs) that answers the gateway
# verbs from one state file under the test's HOME. The feed passes on only the
# fields the screen names (the stand-in's token, key, vault path and secret
# never arrive), its pools' usage is cel quota's own .pools, a save or apply cel
# refuses is shown in its words and changes nothing, and an agent's session
# saves and applies nothing.
_da_acc_standin() { # the dashboard's cel (the $T/bin/cel stub _da_boot made) answers the gateway verbs
  printf '#!/usr/bin/env bash\nexec "%s" "%s" "$@"\n' "$DA_NODE" "$CEL_ROOT/tests/lib/accounts-cel-standin.mjs" > "$T/bin/cel"
  chmod +x "$T/bin/cel"
}
test_dash_app_accounts_feed_passes_named_fields_and_cel_quotas_pool_usage() {
  _da_boot || return 1
  _da_acc_standin
  # the first read can find cel quota still being read on a loaded box (loading: ["usage"]), or its first run
  # failed there (unavailable: ["usage"], tried again by the next ask); read until neither, as the screen does,
  # then judge the answer
  local body i
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    [ "$(jq -c '[.loading, .unavailable]' <<<"$body")" = '[[],[]]' ] && break
    sleep 0.5
  done
  assert_eq "$(jq -c '[.loading, .unavailable, .error]' <<<"$body")" '[[],[],null]' || { _da_down; return 1; }
  # no token, key, vault path or the box's secret reaches the page
  assert_eq "$(grep -c 'SECRET' <<<"$body")" 0 || { _da_down; return 1; }
  assert_eq "$(jq -r '[.. | objects | keys[]] | map(select(. == "token" or . == "api_key" or . == "file" or . == "secret")) | length' <<<"$body")" 0 || { _da_down; return 1; }
  assert_eq "$(jq -c '[.set, .applied, [.pools[].name], [.accounts[] | select(.provider == "claude") | .pool]]' <<<"$body")" \
    '[true,false,["work","personal"],["work","work","personal","personal",null]]' || { _da_down; return 1; }
  assert_eq "$(jq -c '[.workspaces[] | [.name, .pool, .from]]' <<<"$body")" '[["alpha","work","map"],["bundle","personal","map"],["beta","personal","box default"]]' || { _da_down; return 1; }
  # the pools' usage: cel quota's own .pools, passed on unchanged
  assert_eq "$(jq -c '.usage.pools' <<<"$body")" "$("$T/bin/cel" quota --json | jq -c '.pools')" || { _da_down; return 1; }
  assert_eq "$(jq -c '[.usage.pools[] | [.name, .state]]' <<<"$body")" '[["work","free"],["personal","full"]]' || { _da_down; return 1; }
  _da_down
}

# cel dies in node: the page names the error, not node's version, and the log has the whole of it
test_dash_app_accounts_names_the_error_of_a_crashed_command() {
  _da_boot || return 1
  printf 'const status = undefined;\nprocess.stderr.write("api_key=aaaabbbb11112222\\n");\nconsole.log(status.pools);\n' > "$T/crash.mjs"
  printf '#!/usr/bin/env bash\ncase "$*" in "gateway pools"*) exec "%s" "%s" ;; esac\nprintf "[]"\n' "$DA_NODE" "$T/crash.mjs" > "$T/bin/cel"
  local body i
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    [ "$(jq -r '.error // ""' <<<"$body")" != "" ] && break
    sleep 0.3
  done
  assert_eq "$(jq -r .error <<<"$body")" "TypeError: Cannot read properties of undefined (reading 'pools')" || { _da_down; return 1; }
  local line; line="$(grep 'failed: cel gateway pools: exit 1:' "$T/dash.log" | head -1)"
  assert_contains "$line" "crash.mjs:3" || { tail -5 "$T/dash.log"; _da_down; return 1; }
  assert_contains "$line" "api_key=[redacted]" || { _da_down; return 1; }
  _da_down
}

test_dash_app_accounts_save_and_apply_go_through_cel_and_keep_the_state_on_a_refusal() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" draft
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  draft='{"pools":{"work":["a21332","51ac05","fa863d"],"personal":["61e9a2","0a1b2c"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal"}}'
  # a save without the page's token is refused by the dashboard, nothing written
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft")" 403 || { _da_down; return 1; }
  # an invalid draft: cel's faults in its words, nothing written
  assert_eq "$(_da_pl_post /api/v2/accounts/save '{"pools":{"work":["a21332","nope"]}}' "$tok")" 409 || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "'nope' is no claude account in the vault" || { _da_down; return 1; }
  # apply while fa863d is in no pool: cel refuses in its words, nothing applied
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 403 || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "claude account fa863d is in no pool" || { _da_down; return 1; }
  assert_eq "$(jq -c '[.applied, (.config.pools.work | length)]' "$st")" '[false,2]' || { _da_down; return 1; }
  # a valid save: the feed reads it back; apply then applies it
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.saved, .ok]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.pools[] | select(.name == "work") | [.accounts[].id]]')" '[["a21332","51ac05","fa863d"]]' || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.applied, .ok]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '.applied')" true || { _da_down; return 1; }
  _da_down
}

# A box with no pools: the owner's first save builds the split from the screen's own
# draft, through the real server and the stand-in cel, which reads it back as the feed.
test_dash_app_accounts_save_from_no_pools_builds_the_split_through_cel() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" draft
  printf '{"config":{},"applied":false}' > "$st"
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.set, .pools, .default_pool, [.workspaces[] | .pool]]')" '[false,[],null,[null,null,null]]' || { _da_down; return 1; }
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  draft='{"pools":{"work":["a21332","51ac05"],"personal":["61e9a2","fa863d"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal","beta":"personal"}}'
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.saved, .ok]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(jq -c '[.config.pools, .config.default_pool, .config.workspace_pools]' "$st")" \
    "$(jq -c '[.pools, .default_pool, .workspace_pools]' <<<"$draft")" || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.set, [.pools[] | [.name, [.accounts[].id]]], .default_pool, [.workspaces[] | [.name, .pool, .from]]]')" \
    '[true,[["work",["a21332","51ac05"]],["personal",["61e9a2","fa863d"]]],"personal",[["alpha","work","map"],["bundle","personal","map"],["beta","personal","map"]]]' || { _da_down; return 1; }
  _da_down
}

test_dash_app_accounts_save_and_apply_refused_for_an_agent_session() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" before
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/accounts"
  before="$(cat "$st")"
  # the dashboard is an agent's: cel refuses that agent, and nothing is written
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  CEL_DASH_CEL="$T/bin/cel" CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[],\"build\":\"v9.9.9 abc1234\"}" \
    "$PATH" || { _da_down; return 1; }
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  local draft='{"pools":{"work":["a21332","51ac05","fa863d"],"personal":["61e9a2","0a1b2c"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work"}}'
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "gateway pools are the owner's, and this is an agent (widget-orch) - nothing written" || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "this is an agent (widget-orch)" || { _da_down; return 1; }
  assert_eq "$(cat "$st")" "$before" || { _da_down; return 1; }
  # reading the screen's feed stays open to it
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/accounts")" 200 || { _da_down; return 1; }
  _da_down
}

# The Accounts switch: cel's own verb through the real server. The page's token is needed, the id is checked before cel is
# asked, cel's words come back, and the feed reads the switch back.
test_dash_app_account_switch_goes_through_cel_and_refuses_a_missing_token_and_a_bad_id() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json"
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"a21332","on":false}')" 403 || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"a;rm -rf","on":false}' "$tok")" 400 || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"a21332","on":false}' "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.ok, .disabled, .changed, .refused]' "$T/body")" '[true,true,true,null]' || { _da_down; return 1; }
  assert_eq "$(jq -c '.disabled' "$st")" '{"a21332":true}' || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.accounts[] | select(.id == "a21332") | .disabled]')" '[true]' || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"nope","on":false}' "$tok")" 409 || { _da_down; return 1; }
  assert_contains "$(jq -r .refused "$T/body")" "no account nope in the vault" || { _da_down; return 1; }
  _da_down
}

test_dash_app_account_switch_is_refused_for_an_agent_started_dashboard() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" before
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/accounts"
  before="$(cat "$st")"
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  CEL_DASH_CEL="$T/bin/cel" CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[],\"build\":\"v9.9.9 abc1234\"}" \
    "$PATH" || { _da_down; return 1; }
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"a21332","on":false}' "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "an account switch is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing changed" || { _da_down; return 1; }
  assert_eq "$(cat "$st")" "$before" || { _da_down; return 1; }
  _da_down
}

# THE CANVAS VIEW, in a real browser against the real server and `cel`: the
# sample workspace's gadget has no file, so its canvas draws Celestial's
# documented example (six steps, the end nodes, each rule labelled, the
# back-edges with their limit) and fits 1280 wide; an edit made on the canvas
# from the keyboard is checked by the real `cel pipeline save --check`, and
# the problem lands on the rule it names. CEL_DASH_SHOTS keeps the pictures.
test_dash_app_pipeline_canvas_draws_the_example_and_cel_checks_an_edit() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  # the page's other feeds ask Herdr and gh: stand-ins with nothing to say
  mkdir -p "$T/bin"
  printf '#!/usr/bin/env bash\nprintf "{\\"result\\":{\\"agents\\":[],\\"panes\\":[],\\"workspaces\\":[]}}"\n' >"$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' >"$T/bin/gh"
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  trap '_da_down' EXIT
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  local i out chrome
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  mkdir -p "$T/shots"
  chrome="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  out="$(CEL_TEST_CHROME="$chrome" node "$CEL_ROOT/tests/lib/dash-pipeline-canvas.mjs" "http://127.0.0.1:$DASH_PORT" sample/gadget "$T/shots" --edit)" \
    || { echo "the browser run failed: $out"; _da_down; return 1; }
  if printf '%s' "$out" | jq -e .skip >/dev/null 2>&1; then
    echo "SKIP: $(printf '%s' "$out" | jq -r .skip) - set CEL_TEST_CHROME" >&2
    _da_down
    [ -z "${CI:-}" ] && return 2
    return 1
  fi
  echo "canvas: $out" >&2
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then cp "$T"/shots/canvas-*.png "$CEL_DASH_SHOTS"/ 2>/dev/null || true; fi
  j() { printf '%s' "$out" | jq -r "$@"; }
  assert_eq "$(j -c .errors)" "[]" || { _da_down; return 1; }
  assert_eq "$(j .name)" "Canvas of gadget's pipeline" || { _da_down; return 1; }
  assert_eq "$(j -c '[.steps[] | split(":")[0]]')" '["Step 1, Intake (intake)","Step 2, Implement (implement)","Step 3, Review (review)","Step 4, QA (qa)","Step 5, Risk checkpoint (checkpoint)","Step 6, Land (land)"]' || { _da_down; return 1; }
  assert_eq "$(j '.steps[1]')" "Step 2, Implement (implement): agent, runs sandbox · daytona · code image" || { _da_down; return 1; }
  assert_eq "$(j -c .ends)" '["End: ask, a decision card for you","End: park, parked with the product agent","End: done, the run ends"]' || { _da_down; return 1; }
  assert_eq "$(j '.rules[0]')" "From Review, if verdict=changes, to Implement; goes back at most 3 times (implement's max_rounds)" || { _da_down; return 1; }
  assert_eq "$(j '.rules | length')" 6 || { _da_down; return 1; }
  assert_eq "$(j .implicit)" 12 || { _da_down; return 1; }
  assert_eq "$(j .fits)" true || { _da_down; return 1; }
  for i in light dark; do
    [ "$(j ".contrast.$i.low >= 4.5")" = true ] || { echo "$i text contrast $(j -c ".contrast.$i")"; _da_down; return 1; }
  done
  # the edit, from the keyboard: cel's own words on the rule, focus back on it
  assert_eq "$(j .dialog)" "A rule of Review, to implement" || { _da_down; return 1; }
  assert_eq "$(j .focusBack)" "steps.review.next[0]" || { _da_down; return 1; }
  assert_eq "$(j .invalid)" true || { _da_down; return 1; }
  assert_contains "$(j .problem)" "steps.review.next[0].if: \"maybe\" is not one of verdict's choices" || { _da_down; return 1; }
  assert_contains "$(j .status)" "Changed review's rule: if verdict=maybe, to implement." || { _da_down; return 1; }
  assert_eq "$(j .connect)" "Connect: a new rule" || { _da_down; return 1; }
  # nothing was written: gadget still has no file
  [ ! -e "$SAMPLE_WS/.cel/pipelines/gadget.yaml" ] || { echo "the canvas wrote gadget's file"; _da_down; return 1; }
  _da_down
}

# A PAGE LEFT OPEN ACROSS A RESTART. Every install restarts the dashboard, and
# the server makes a new control token at each start. A page opened before the
# restart holds the old one, and its actions were refused ("invalid CSRF token")
# until someone reloaded it. Here the page is opened on the real server, the
# server is restarted on the same port (the page's origin), and the page acts
# through its own code: the app's Validate on the Pipelines screen, and the
# classic page's own post(). Both must go through, with no reload.
# _dtr_case <app|classic>: its report is the last line of $T/out.<mode>.
# Returns 3 when no headless Chrome is on the box.
_dtr_case() {
  local mode="$1" go="$T/go.$1" before after i bp
  rm -f "$go"
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  _dash_launch "$T/dash.$mode.log" "$DTR_CFG" "$T/bin:$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  before="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-token-browser.mjs" "$mode" "http://127.0.0.1:$DASH_PORT" "$go" \
    >"$T/out.$mode" 2>"$T/err.$mode" &
  bp=$!
  for i in $(seq 1 300); do grep -qE '^(OPENED|\{)' "$T/out.$mode" 2>/dev/null && break; kill -0 "$bp" 2>/dev/null || break; sleep 0.2; done
  if grep -q '"skip"' "$T/out.$mode" 2>/dev/null; then wait "$bp" 2>/dev/null; return 3; fi
  grep -q '^OPENED$' "$T/out.$mode" || { wait "$bp" 2>/dev/null; echo "the $mode page never opened: $(cat "$T/out.$mode") $(cat "$T/err.$mode")"; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  _dash_launch "$T/dash.$mode.restarted.log" "$DTR_CFG" "$T/bin:$PATH" || { wait "$bp" 2>/dev/null; return 1; }
  [ "$DASH_PORT" = "$PORT" ] || { echo "the restarted dashboard is on $DASH_PORT, not $PORT"; wait "$bp" 2>/dev/null; return 1; }
  after="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  [ "$before" != "$after" ] || { echo "the restart kept the same control token: the page would not be stale"; wait "$bp" 2>/dev/null; return 1; }
  : >"$go"
  wait "$bp" || { echo "the $mode browser run failed: $(cat "$T/err.$mode")"; return 1; }
}
test_dash_app_a_page_open_across_a_restart_still_acts() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  mkdir -p "$T/bin"
  printf '#!/usr/bin/env bash\nprintf "{\\"result\\":{\\"agents\\":[]}}"\n' >"$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' >"$T/bin/gh"
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  # a fixed port, reserved: the restarted server must answer the origin the page holds
  port_reserve PORT || { rm -rf "$T"; return 1; }
  DTR_CFG="{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":$PORT,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}"
  DA_CHROME="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  trap '_da_down' EXIT
  local rc shown
  _dtr_case app; rc=$?
  if [ "$rc" = 3 ]; then echo "SKIP: no headless chrome on this box - set CEL_TEST_CHROME" >&2; _da_down; [ -z "${CI:-}" ] && return 2; return 1; fi
  [ "$rc" = 0 ] || { _da_down; return 1; }
  shown="$(tail -n 1 "$T/out.app" | jq -r .shown)"
  echo "app: $shown" >&2
  assert_contains "$shown" "Valid: " || { _da_down; return 1; }
  _dtr_case classic || { _da_down; return 1; }
  assert_eq "$(tail -n 1 "$T/out.classic" | jq -c '[.ok, .shown]')" '[false,"unknown action"]' || { _da_down; return 1; }
  _da_down
}

# The Bots table at 1280, 1512 and 1920, and on a phone (360): every control of every row (a bot's switch, Run now and Details, a
# template's Add from template) sits whole inside the screen and inside the table's own scroller, the table and the page do not
# scroll sideways, no cell of three words or more is set a word to a line, and no leaf sticks out of its cell. Both schemes.
test_dash_app_bots_actions_stay_in_view_at_1280_1512_1920_and_360() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  CONTRAST_ONLY=bots,bots-1280,bots-1920,bots-360 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/b.json"
  assert_eq "$(jq -c .errors "$T/b.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in bots bots-1280 bots-1920 bots-360; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, fit: (.botsFit // null | if . == null then null else {controls, cut, tableSideways, pageSideways, wordPerLine, spills} end)}' "$T/b.json")"
      assert_eq "$got" '{"error":null,"fit":{"controls":15,"cut":[],"tableSideways":false,"pageSideways":false,"wordPerLine":[],"spills":[]}}' || { echo "$v $s: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# The Hosts cards at 1440 and 1280, both schemes: no two cards overlap, no card's content sticks out of it, and the page does not scroll sideways.
test_dash_app_hosts_cards_fit_at_1440_and_1280() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  CONTRAST_ONLY=hosts,hosts-1280 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/g.json"
  assert_eq "$(jq -c .errors "$T/g.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in hosts hosts-1280; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, measured: ((.geometry.cards // 0) > 0), overlaps: (.geometry.overlaps // []), spills: (.geometry.spills // []), overflowX: (.geometry.page_overflow_x // null), tallRows: (.geometry.rows_tall // null), evenCards: ((.geometry.card_height_spread // 999) <= 1), weekSpills: (.geometry.week_spills // null)}' "$T/g.json")"
      assert_eq "$got" '{"error":null,"measured":true,"overlaps":[],"spills":[],"overflowX":0,"tallRows":[],"evenCards":true,"weekSpills":0}' || { echo "$v $s: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# Every route of the app at a phone's width (360 and 375): no page scrolls sideways. A route that does names its widest element
# outside any scroll box, so the failure says what to fix. The fixture holds the long rows phones meet: a recurring job with a
# long name, an account with a long email and pool, every skill kind, a host with every bar.
test_dash_app_every_route_fits_a_phone_at_360_and_375() {
  [ -n "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome() || '')")" ] || { echo "SKIP: no headless chrome"; return 0; }
  _da_boot
  local p; p="$(node "$CEL_ROOT/tests/lib/dash-app-phone.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-phone" "$CEL_ROOT/tests/fixtures/dash-v2")"
  local over; over="$(jq -c '[.errors, (.results | map(select(.over == true or .error != null) | {route, width, doc, cut, widest, error}))]' <<<"$p")"
  assert_eq "$over" '[[],[]]' || { echo "$over" | cut -c1-4000; _da_down; return 1; }
  _da_down
}
