# shellcheck shell=bash
# The dashboard's Needs-you panel answers owner decisions through the
# real `cel decide`, behind the dashboard's Host and CSRF guard.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/fake-units.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)
# every question needs real context
DD_CTX="The widget build broke after the alpha merge and the beta release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, beta slips."

_dd_boot() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/inbox" "$T/home"
  printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[],\"workspaces\":[],\"panes\":[]}}'" > "$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$T/bin/gh"
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  # cel decide takes an answer as the dashboard's only from the cel-dash
  # unit's own main process: systemd's word for it (tests/lib/fake-units.sh)
  fake_units_install "$T/bin" "$T/units"
  mkdir -p "$T/bundle"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  bundle: {path: "%s/bundle"}\n' "$T" "$T" > "$T/registry.yaml"
  # a test may declare people (DD_PEOPLE) and say which one this login is (DD_ME)
  printf 'name: alpha\n%s' "${DD_PEOPLE:-}" > "$T/alpha/workspace.yaml"
  [ -z "${DD_ME:-}" ] || printf 'me: %s\n' "$DD_ME" > "$T/alpha/workspace.local.yaml"
  printf 'name: bundle\n' > "$T/bundle/workspace.yaml"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
  ID="$(CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$DD_CTX" \
    --title "pick a style" --option "flat::quick" --option "glossy::pretty" --recommend 2 2>/dev/null)"
  # however the test ends - a failed assert included - the server goes too
  trap '_dd_down' EXIT
  # DD_NODE_OPTIONS and DD_SERVER: a test may start the server preloaded, or
  # from a script of its own
  [ -z "${DD_NODE_OPTIONS:-}" ] || export NODE_OPTIONS="$DD_NODE_OPTIONS"
  _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]${DD_CFG_EXTRA:-}}" \
    "$T/bin:$PATH" ${DD_SERVER:+"$DD_SERVER"} || return 1
  unset NODE_OPTIONS
  PATH="$T/bin:$PATH" fake_unit "$T/units" cel-dash.service "$DASH_PID"
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
# the classic page and the decisions panel it loads from /decisions.js
_dd_page() {
  curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/classic" && curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/decisions.js"
}
_dd_down() {
  # the server runs under its own process group (_dash_launch): stop and join it,
  # CLI children included, BEFORE the fixture is removed
  _dash_stop_group "${DASH_PID:-}"
  DASH_PID=""; if [ -n "${T:-}" ]; then rm -rf "$T"; fi; T=""; trap - EXIT
}
_dd_post() { # <body> [extra curl args...]
  local b="$1"; shift
  curl -s -m 20 -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' "$@" \
    -d "$b" "http://127.0.0.1:$DASH_PORT/api/decide"
}

test_dash_needs_you_lists_and_answers_through_cel_decide() {
  _dd_boot
  local st; st="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state")"
  assert_eq "$(printf '%s' "$st" | jq -r '.needsYou[0].title')" "pick a style"
  assert_eq "$(printf '%s' "$st" | jq -r '.needsYou[0].recommended')" "2"
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"value\":\"glossy\"}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null)" ""
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" 'ANSWER to "pick a style": glossy'
  # the dashboard's own call has no terminal and needs none: its record says
  # how the answer was given
  assert_eq "$(jq -r 'select(.kind == "resolution") | [.by, .via] | join(" ")' "$T/inbox/alpha.jsonl")" "dashboard dashboard"
  # the page carries the panel and its client script parses
  # the panel's client script parses
  curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/decisions.js" > "$T/decisions.js"
  node --check "$T/decisions.js"
  _dd_down
}

# A list read that began before the answer still names the card: when it ends, the card he answered does not come back.
test_dash_an_answered_card_stays_gone_when_an_older_read_ends() {
  local W i got; W="$(mktemp -d)"
  # `cel decide list` answers as it was when asked, 2 s later, while $W/slow is there
  printf '#!/bin/bash\ncase "$*" in *"/bin/cel decide list "*) if [ -f %q ]; then echo x >> %q; o="$(/bin/bash "$@")"; sleep 2; [ -z "$o" ] || printf "%%s\\n" "$o"; exit 0; fi ;; esac\nexec /bin/bash "$@"\n' "$W/slow" "$W/reads" > "$W/bash"; chmod +x "$W/bash"
  export CEL_DASH_REREAD_FLOOR_MS=6000
  PATH="$W:$PATH" _dd_boot
  local url="http://127.0.0.1:$DASH_PORT/api/v2/decisions?ws=alpha"
  for i in {1..40}; do curl -sf -m 20 "$url" | jq -e '.loading == [] and (.items | length) == 1' >/dev/null && break; sleep 0.2; done
  sleep 6.2; touch "$W/slow"
  CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$DD_CTX" --title "how many?" --option "2::two" --option "1::one" >/dev/null 2>&1
  curl -sf -m 20 "$url" >/dev/null
  for i in {1..40}; do [ ! -s "$W/reads" ] || break; sleep 0.05; done; sleep 0.5
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"value\":\"glossy\"}" -H "x-cel-csrf: $TOKEN")" "200"
  for i in {1..12}; do
    got="$(curl -sf -m 20 "$url" | jq -c '[.items[].title]')"
    [[ "$got" != *"pick a style"* ]] || { echo "ask $i after the answer: $got"; return 1; }
    sleep 0.3
  done
  assert_eq "$got" '["how many?"]'
  _dd_down; rm -rf "$W"
}

# One workspace's mailbox that cannot be read keeps no other workspace's new card off the page.
test_dash_an_unreadable_mailbox_keeps_no_other_card_off_the_page() {
  _dd_boot
  local i got="" url="http://127.0.0.1:$DASH_PORT/api/v2/decisions?ws=alpha"
  for i in {1..40}; do curl -sf -m 20 "$url" | jq -e '.loading == [] and (.items | length) == 1' >/dev/null && break; sleep 0.2; done
  printf '{}\n' > "$T/inbox/bundle.jsonl"; chmod 000 "$T/inbox/bundle.jsonl"
  CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$DD_CTX" --title "how many?" --option "2::two" --option "1::one" >/dev/null 2>&1
  for i in {1..60}; do
    got="$(curl -sf -m 20 "$url" | jq -c '[.items[].title] | sort')"
    [[ "$got" != *"how many?"* ]] || break
    sleep 0.5
  done
  assert_eq "$got" '["how many?","pick a style"]'
  _dd_down
}

test_dash_drop_needs_a_reason_and_tells_the_asker() {
  _dd_boot
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"drop\",\"value\":\"\"}" -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"drop\",\"value\":\"moot\"}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" 'DROPPED'
  assert_eq "$(jq -r 'select(.kind == "resolution") | .via' "$T/inbox/alpha.jsonl")" dashboard
  _dd_down
}

test_dash_decide_refuses_missing_csrf_and_alien_host() {
  _dd_boot
  local body="{\"id\":\"$ID\",\"action\":\"answer\",\"value\":\"flat\"}"
  assert_eq "$(_dd_post "$body")" "403"
  assert_eq "$(_dd_post "$body" -H 'x-cel-csrf: wrong-token-wrong-token-wrong-token')" "403"
  assert_eq "$(_dd_post "$body" -H "x-cel-csrf: $TOKEN" -H 'Host: evil.example')" "403"
  assert_eq "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/decide")" "404"
  # nothing was answered
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .title)" "pick a style"
  _dd_down
}

# A button sends its 1-based index, so a numeric label is
# recorded as clicked; free text from the box is free text even if digits.
test_dash_option_buttons_answer_by_index() {
  _dd_boot
  local id2; id2="$(CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$DD_CTX" \
    --title "how many?" --option "2::two" --option "1::one" 2>/dev/null)"
  assert_eq "$(_dd_post "{\"id\":\"$id2\",\"action\":\"answer\",\"option\":1}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" '"how many?": 2 '
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"value\":\"1\"}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" '"pick a style": 1 '
  # the page sends the index, not the label
  assert_contains "$(_dd_page)" "option:+b.dataset.n"
  _dd_down
}

# The app sends the label it showed beside the number: a re-ask that moved
# the options since the page drew them is refused and stays open, never
# answered with whatever now sits at that number.
test_dash_option_with_a_stale_label_is_refused() {
  _dd_boot
  CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$DD_CTX" \
    --title "pick a style" --option "glossy::pretty" --option "flat::quick" >/dev/null 2>&1
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":2,\"label\":\"glossy\"}" -H "x-cel-csrf: $TOKEN")" "409"
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":3,\"label\":\"glossy\"}" -H "x-cel-csrf: $TOKEN")" "409"
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .id)" "$ID"
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":1,\"label\":\"glossy\"}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" '"pick a style": glossy'
  _dd_down
}

# b108: a 409 cel gives in its own words (here, a label the question no longer has) is `refused` in x-cel-outcome: cel
# answered, so nothing was recorded and the page says the words. The mark is the page's only read of the outcome.
test_dash_decide_409_from_cel_words_says_refused_in_the_outcome_header() {
  _dd_boot
  CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$DD_CTX" \
    --title "pick a style" --option "glossy::pretty" --option "flat::quick" >/dev/null 2>&1
  local hdr
  hdr="$(curl -s -m 20 -o /dev/null -D - -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":2,\"label\":\"glossy\"}" "http://127.0.0.1:$DASH_PORT/api/decide" | tr -d '\r')"
  assert_contains "$hdr" "HTTP/1.1 409" || { echo "$hdr"; _dd_down; return 1; }
  assert_contains "$hdr" "x-cel-outcome: refused" || { echo "$hdr"; _dd_down; return 1; }
  _dd_down
}

# Go with the recommendation sends the option, its label AND the recommendation the page showed (ifRecommended). A
# re-ask that moved the recommendation - the options, and so the label, unchanged - is refused by cel, nothing is
# recorded, the card stays open, and the feed the page reads next already says what it recommends now.
test_dash_recommendation_answer_is_refused_after_a_reask_and_the_feed_shows_the_new_one() {
  _dd_boot
  CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$DD_CTX" \
    --title "pick a style" --option "flat::quick" --option "glossy::pretty" --recommend 1 >/dev/null 2>&1
  local body code
  body="$(curl -s -m 20 -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -w '\n%{http_code}' -d "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":2,\"label\":\"glossy\",\"ifRecommended\":2}" \
    "http://127.0.0.1:$DASH_PORT/api/decide")"
  code="$(printf '%s' "$body" | tail -n1)"
  assert_eq "$code" "409" || { _dd_down; return 1; }
  assert_contains "$body" 'the question changed - it recommended option 2, and now recommends option 1 "flat"' || { _dd_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .id)" "$ID" || { _dd_down; return 1; }
  assert_eq "$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/decisions?ws=all" | jq -r --arg id "$ID" '.items[] | select(.id == $id) | .recommended')" "1" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":1,\"label\":\"flat\",\"ifRecommended\":1}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" '"pick a style": flat'
  assert_eq "$(jq -r 'select(.kind == "resolution") | [.answer, .recommended, .via] | join(" ")' "$T/inbox/alpha.jsonl")" "flat true dashboard"
  _dd_down
}

# ...and a re-ask that lands AFTER the server's own check, while its `cel
# decide answer` runs, is refused there: the label goes along (--label) and
# is checked again under the mailbox lock. Held here, so the re-ask lands in
# that window every time.
test_dash_a_reask_during_the_answer_is_refused_by_cel_decide() {
  _dd_boot
  local lk p i
  exec {lk}>>"$T/inbox/alpha.decide.lock"; flock "$lk"
  # (the request goes without the lock's descriptor, which would hold it)
  ( exec {lk}>&-; _dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":2,\"label\":\"glossy\"}" -H "x-cel-csrf: $TOKEN" > "$T/code" ) &
  p=$!
  for i in $(seq 1 100); do pgrep -f "decide answer $ID --option 2" >/dev/null && break; sleep 0.1; done
  pgrep -f "decide answer $ID --option 2" >/dev/null || { echo "the server never ran cel decide answer"; exec {lk}>&-; wait "$p"; _dd_down; return 1; }
  # the asker's re-ask, as `cel decide ask` appends it: option 2 is flat now
  jq -nc --arg ref "$ID" --arg ts "$(date -Is)" --arg id "$(date +%s%N)" \
    '{title: "pick a style", message: "pick a style", asker: "alpha-orch", recommended: null, prs: [], topic: "owner",
      options: [{label: "glossy", tradeoff: "pretty"}, {label: "flat", tradeoff: "quick"}],
      id: $id, ts: $ts, to: "owner", from: "alpha-orch", kind: "update", ref: $ref}' >> "$T/inbox/alpha.jsonl"
  exec {lk}>&-
  wait "$p"
  assert_eq "$(cat "$T/code")" 409 || { _dd_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .id)" "$ID" || { _dd_down; return 1; }
  _dd_down
}

# Two tabs answering the same decision at once: one wins, the asker hears once.
test_dash_concurrent_answers_resolve_once() {
  _dd_boot
  # wait on THESE pids only: a bare `wait` also waits on the dash server
  # itself, which never exits - that hung the suite (and its box-wide lock)
  local i pids=""; for i in 1 2 3 4; do
    _dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":$(( (i % 2) + 1 ))}" -H "x-cel-csrf: $TOKEN" -m 20 > "$T/code.$i" &
    pids="$pids $!"
  done
  # shellcheck disable=SC2086
  wait $pids
  assert_eq "$(cat "$T"/code.* | grep -o 200 | grep -c . || true)" "1"
  assert_eq "$(jq -c 'select(.kind == "resolution")' "$T/inbox/alpha.jsonl" | grep -c . || true)" "1"
  assert_eq "$(jq -c 'select(.to == "alpha-orch")' "$T/inbox/alpha.jsonl" | grep -c . || true)" "1"
  _dd_down
}

# An option the decision does not have is refused, never
# recorded as the free-text answer "9".
test_dash_refuses_an_option_the_decision_does_not_have() {
  _dd_boot
  local code; code="$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":9}" -H "x-cel-csrf: $TOKEN")"
  [ "$code" = 400 ] || [ "$code" = 409 ] || { echo "option 9 accepted: $code"; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .title)" "pick a style"
  assert_eq "$(jq -c 'select(.to == "alpha-orch")' "$T/inbox/alpha.jsonl")" ""
  _dd_down
}

# ...and malformed JSON is the client's error (400), not a server 500.
test_dash_decide_malformed_json_is_a_400() {
  _dd_boot
  assert_eq "$(_dd_post '{not json' -H "x-cel-csrf: $TOKEN")" "400"
  _dd_down
}

_dd_ask() { # <ws> args...
  local ws="$1"; shift
  CEL_INBOX_ME="$ws-orch" "$CEL_ROOT/bin/cel" decide ask --workspace "$ws" --context "$DD_CTX" "$@" 2>/dev/null
}

# Decisions are grouped by workspace; inside a group urgent first,
# then the ones that block something, then oldest first.
test_dash_groups_and_orders_decisions() {
  _dd_boot
  _dd_ask bundle --title "bundle plain" --option "a::x" >/dev/null
  _dd_ask alpha --title "alpha blocks" --option "a::x" --blocks "the release" >/dev/null
  _dd_ask alpha --title "alpha urgent" --option "a::x" --recommend 1 --urgent >/dev/null
  local st; st="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state")"
  assert_eq "$(printf '%s' "$st" | jq -r '[.needsYouGroups[].workspace] | join(",")')" "alpha,bundle"
  assert_eq "$(printf '%s' "$st" | jq -r '.needsYouGroups[0].items | map(.title) | join("|")')" "alpha urgent|alpha blocks|pick a style"
  assert_eq "$(printf '%s' "$st" | jq -r '.needsYouGroups[0].count')" "3"
  assert_eq "$(printf '%s' "$st" | jq -r '.needsYouGroups[0].recommended')" "2"
  assert_eq "$(printf '%s' "$st" | jq -r '.needsYou | length')" "4"
  # the page lands on needs you, and no browser confirm() remains
  local page; page="$(_dd_page)"
  assert_contains "$page" "accept all recommended"
  if printf '%s' "$page" | grep -q 'confirm('; then echo "page still uses confirm()"; return 1; fi
  _dd_down
}

# The app's decisions screen reads /api/v2/decisions: each open record whole,
# per workspace filter. A routine notice (routine: true, P3's noise class) is
# in the feed for the screen to keep apart, and never in the home's count.
test_dash_app_decisions_feed_is_whole_records_per_workspace() {
  _dd_boot
  _dd_ask bundle --title "bundle plain" --option "a::x" >/dev/null
  jq -nc --arg id "$(date +%s%N)" --arg ts "$(date -Is)" \
    '{id: $id, ts: $ts, to: "owner", from: "alpha-orch", kind: "decision", title: "widget#30 landed", options: [], routine: true, notice: "landed"}' \
    >> "$T/inbox/alpha.jsonl"
  local base="http://127.0.0.1:$DASH_PORT/api/v2" one all home
  one="$(curl -sf -m 20 "$base/decisions?ws=alpha")"
  assert_eq "$(printf '%s' "$one" | jq -r '[.items[].title] | sort | join("|")')" "pick a style|widget#30 landed"
  assert_eq "$(printf '%s' "$one" | jq -r '.items[] | select(.title == "pick a style") | .options[1].tradeoff + " " + (.recommended | tostring) + " " + .asker')" "pretty 2 alpha-orch"
  assert_eq "$(printf '%s' "$one" | jq -r '.items[] | select(.routine) | .notice')" "landed"
  assert_eq "$(printf '%s' "$one" | jq -c '[.loading, .unavailable]')" '[[],[]]'
  all="$(curl -sf -m 20 "$base/decisions?ws=all")"
  assert_eq "$(printf '%s' "$all" | jq -r '[.items[].workspace] | sort | join(",")')" "alpha,alpha,bundle"
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "$base/decisions?ws=nope")" "400"
  home="$(curl -sf -m 30 "$base/home?ws=all")"
  assert_eq "$(printf '%s' "$home" | jq -c '.needsYou | [.total, (.by | map(.ws + ":" + (.n | tostring)) | sort)]')" '[2,["alpha:1","bundle:1"]]'
  _dd_down
}

# Bulk accept answers exactly the listed ids, each with its option, through
# the guarded path; one that is refused stays open and says why.
test_dash_bulk_accept_sends_only_listed_ids_and_keeps_refusals() {
  _dd_boot
  local a b c
  a="$(_dd_ask alpha --title "q-a" --option "one::x" --option "two::y" --recommend 2)"
  b="$(_dd_ask alpha --title "q-b" --option "one::x" --recommend 1)"
  c="$(_dd_ask alpha --title "q-c" --option "one::x" --recommend 1)"
  local url="http://127.0.0.1:$DASH_PORT/api/decide-bulk"
  local body="{\"items\":[{\"id\":\"$a\",\"option\":2},{\"id\":\"$b\",\"option\":7}]}"
  assert_eq "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -d "$body" "$url")" "403"
  local out; out="$(curl -s -m 30 -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" -d "$body" "$url")"
  assert_eq "$(printf '%s' "$out" | jq -r --arg a "$a" '.results[] | select(.id == $a) | .ok')" "true"
  assert_eq "$(printf '%s' "$out" | jq -r --arg b "$b" '.results[] | select(.id == $b) | .ok')" "false"
  assert_contains "$(printf '%s' "$out" | jq -r --arg b "$b" '.results[] | select(.id == $b) | .error')" "has no option 7"
  local open; open="$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .title | sort | tr '\n' ',')"
  assert_eq "$open" "pick a style,q-b,q-c,"
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" '"q-a": two'
  assert_eq "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" -d '{"items":[]}' "$url")" "400"
  _dd_down
}

# The batch takes each card's own action - defer until a time, the recommendation, or a drop with its reason - and
# every card's result comes back on its own: a card that no longer recommends what the page showed is refused, the rest are done.
test_dash_batch_takes_each_cards_action_and_reports_each() {
  _dd_boot
  local a b c d
  a="$(_dd_ask alpha --title "q-a" --option "one::x" --option "two::y" --recommend 2)"
  b="$(_dd_ask alpha --title "q-b" --option "one::x" --recommend 1)"
  c="$(_dd_ask alpha --title "q-c" --option "one::x")"
  d="$(_dd_ask alpha --title "q-d" --option "one::x")"
  local url="http://127.0.0.1:$DASH_PORT/api/decide-bulk"
  local body="{\"items\":[{\"id\":\"$a\",\"action\":\"defer\",\"value\":\"tomorrow\"},{\"id\":\"$b\",\"action\":\"answer\",\"option\":1,\"label\":\"one\",\"ifRecommended\":1},{\"id\":\"$c\",\"action\":\"answer\",\"option\":1,\"label\":\"one\",\"ifRecommended\":1},{\"id\":\"$d\",\"action\":\"drop\",\"value\":\"not for me\"}]}"
  local out; out="$(curl -s -m 30 -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" -d "$body" "$url")"
  assert_eq "$(printf '%s' "$out" | jq -r --arg a "$a" '.results[] | select(.id == $a) | .ok')" "true"
  assert_eq "$(printf '%s' "$out" | jq -r --arg b "$b" '.results[] | select(.id == $b) | .ok')" "true"
  assert_eq "$(printf '%s' "$out" | jq -r --arg c "$c" '.results[] | select(.id == $c) | .ok')" "false"
  assert_eq "$(printf '%s' "$out" | jq -r --arg c "$c" '.results[] | select(.id == $c) | (.error | length > 0)')" "true"
  assert_eq "$(printf '%s' "$out" | jq -r --arg d "$d" '.results[] | select(.id == $d) | .ok')" "true"
  # the deferred card is not in the open list; the refused one stays open; the dropped and answered ones are closed
  local open; open="$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .title | sort | tr '\n' ',')"
  assert_eq "$open" "pick a style,q-c,"
  _dd_down
}

# One click closes a stale decision with a fixed reason, through the same
# guarded path a typed drop takes.
test_dash_one_click_close_sends_the_fixed_reason() {
  _dd_boot
  local page; page="$(_dd_page)"
  assert_contains "$page" 'data-why="already done"'
  assert_contains "$page" 'data-why="no longer needed"'
  assert_contains "$page" "action:'drop',value:b.dataset.why"
  # the guard still stands in front of it
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"drop\",\"value\":\"already done\"}")" "403"
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"drop\",\"value\":\"already done\"}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" 'DROPPED "pick a style": already done'
  _dd_down
}

# A ROUTINE NOTICE (cel decide notice) never needs the owner: the classic
# page leaves it out of needs-you and its counts and keeps it apart as
# `notices`, its card the two one-click closes and no choice.
test_dash_classic_keeps_routine_notices_out_of_needs_you() {
  _dd_boot
  local n; n="$(CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide notice landed --workspace alpha --title "PR #7 landed" 2>/dev/null)"
  [ -n "$n" ] || { echo "the notice was not filed"; _dd_down; return 1; }
  local st; st="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state")"
  assert_eq "$(jq -c '[(.needsYou | map(.title)), (.needsYouGroups | map(.count)), (.notices | map(.title))]' <<< "$st")" \
    '[["pick a style"],[1],["PR #7 landed"]]' || { echo "$st" | jq -c '{needsYou, notices}'; _dd_down; return 1; }
  local card; card="$(node -e '
    const fs=require("fs"),vm=require("vm");
    const esc=s=>String(s==null?"":s).replace(/[&<>"\x27]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","\x27":"&#39;"}[c]));
    const ctx={localStorage:{getItem:()=>null,setItem(){}},esc};vm.createContext(ctx);
    vm.runInContext(fs.readFileSync(process.argv[1],"utf8"),ctx);
    console.log(ctx.nyCard(JSON.parse(process.argv[2]),false));
  ' "$CEL_ROOT/tools/dash/decisions.js" "$(jq -c '.notices[0]' <<< "$st")")"
  assert_contains "$card" 'data-why="already done"' || { _dd_down; return 1; }
  assert_contains "$card" 'data-why="no longer needed"' || { _dd_down; return 1; }
  assert_contains "$card" '>landed<' || { echo "$card"; _dd_down; return 1; }
  case "$card" in *'class="opt'*|*'class="accept'*|*'free-text answer'*) echo "a notice offered a choice: $card"; _dd_down; return 1 ;; esac
  assert_eq "$(_dd_post "{\"id\":\"$n\",\"action\":\"drop\",\"value\":\"already done\"}" -H "x-cel-csrf: $TOKEN")" "200" || { _dd_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .title)" "pick a style" || { _dd_down; return 1; }
  _dd_down
}

# AN OWNER TO-DO (cel decide todo) on the dashboard: in needs-you and the app
# feed as its own kind (todo: true, its action), its classic card the three
# answers and no choice, and each answer - task, not_for_me with a reason,
# done - posted as action "todo" and recorded through `cel decide answer`,
# via the dashboard. A question's answer is refused on a to-do, and a to-do's
# on a question.
test_dash_answers_an_owner_todo_task_not_for_me_or_done() {
  _dd_boot
  local happened="Production payments need three steps in the payment dashboard that only the account owner can take."
  local t n d
  t="$(CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide todo --workspace alpha --title "Do the dashboard steps" \
    --happened "$happened" --action "Finish the three steps in the payment dashboard" 2>/dev/null)"
  n="$(CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide todo --workspace alpha --title "Sign the hosting terms" --happened "$happened" 2>/dev/null)"
  d="$(CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide todo --workspace alpha --title "Top up the credit" --happened "$happened" 2>/dev/null)"
  [ -n "$t" ] && [ -n "$n" ] && [ -n "$d" ] || { echo "the to-dos were not filed"; _dd_down; return 1; }
  local one; one="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/decisions?ws=alpha")"
  assert_eq "$(printf '%s' "$one" | jq -c --arg t "$t" '.items[] | select(.id == $t) | [.todo, .action, .options]')" \
    '[true,"Finish the three steps in the payment dashboard",[]]' || { _dd_down; return 1; }
  local st; st="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state")"
  assert_eq "$(jq -c '[.needsYou[] | select(.todo) | .title] | sort' <<< "$st")" '["Do the dashboard steps","Sign the hosting terms","Top up the credit"]' || { _dd_down; return 1; }
  local card; card="$(node -e '
    const fs=require("fs"),vm=require("vm");
    const esc=s=>String(s==null?"":s).replace(/[&<>"\x27]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","\x27":"&#39;"}[c]));
    const ctx={localStorage:{getItem:()=>null,setItem(){}},esc};vm.createContext(ctx);
    vm.runInContext(fs.readFileSync(process.argv[1],"utf8"),ctx);
    console.log(ctx.nyCard(JSON.parse(process.argv[2]),false));
  ' "$CEL_ROOT/tools/dash/decisions.js" "$(jq -c --arg t "$t" '.needsYou[] | select(.id == $t)' <<< "$st")")"
  assert_contains "$card" '>to-do<' || { echo "$card"; _dd_down; return 1; }
  assert_contains "$card" 'data-outcome="task"' || { _dd_down; return 1; }
  assert_contains "$card" 'data-outcome="done"' || { _dd_down; return 1; }
  assert_contains "$card" 'class="nfm"' || { _dd_down; return 1; }
  assert_contains "$card" 'Finish the three steps in the payment dashboard' || { _dd_down; return 1; }
  case "$card" in *'class="opt'*|*'class="accept'*|*'free-text answer'*) echo "a to-do offered a choice: $card"; _dd_down; return 1 ;; esac
  # an option or words are no answer to a to-do; a to-do's answer none to a question
  assert_eq "$(_dd_post "{\"id\":\"$t\",\"action\":\"answer\",\"value\":\"yes\"}" -H "x-cel-csrf: $TOKEN")" "409" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"todo\",\"outcome\":\"done\"}" -H "x-cel-csrf: $TOKEN")" "409" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$t\",\"action\":\"todo\",\"outcome\":\"maybe\"}" -H "x-cel-csrf: $TOKEN")" "400" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$n\",\"action\":\"todo\",\"outcome\":\"not_for_me\"}" -H "x-cel-csrf: $TOKEN")" "400" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$t\",\"action\":\"todo\",\"outcome\":\"task\"}")" "403" || { _dd_down; return 1; }
  assert_eq "$(jq -c 'select(.kind == "resolution")' "$T/inbox/alpha.jsonl")" "" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$t\",\"action\":\"todo\",\"outcome\":\"task\"}" -H "x-cel-csrf: $TOKEN")" "200" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$n\",\"action\":\"todo\",\"outcome\":\"not_for_me\",\"value\":\"the lead signs those\"}" -H "x-cel-csrf: $TOKEN")" "200" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$d\",\"action\":\"todo\",\"outcome\":\"done\"}" -H "x-cel-csrf: $TOKEN")" "200" || { _dd_down; return 1; }
  assert_eq "$(jq -r 'select(.kind == "resolution") | [.by, .via, .outcome, .answer] | join("|")' "$T/inbox/alpha.jsonl")" \
    "$(printf '%s\n' "dashboard|dashboard|task|made a task: Finish the three steps in the payment dashboard" \
      "dashboard|dashboard|not_for_me|not for me: the lead signs those" "dashboard|dashboard|done|done")" || { _dd_down; return 1; }
  local mail; mail="$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")"
  assert_contains "$mail" 'TO-DO "Do the dashboard steps": made a task' || { echo "$mail"; _dd_down; return 1; }
  assert_contains "$mail" 'TO-DO "Sign the hosting terms": not for me: the lead signs those' || { _dd_down; return 1; }
  assert_contains "$mail" 'TO-DO "Top up the credit": done' || { _dd_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .title)" "pick a style" || { _dd_down; return 1; }
  _dd_down
}

# A batch's "not for me" on an owner to-do is refused in the page's own words - a to-do's not for me needs its reason, one
# at a time - and the to-do stays open; the question in the same batch is still dropped.
test_dash_batch_refuses_a_drop_on_an_owner_todo() {
  _dd_boot
  local t out
  t="$(CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide todo --workspace alpha --title "Sign the hosting terms" \
    --happened "Production payments need three steps in the payment dashboard that only the account owner can take." 2>/dev/null)"
  [ -n "$t" ] || { echo "the to-do was not filed"; _dd_down; return 1; }
  out="$(curl -s -m 30 -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d "{\"items\":[{\"id\":\"$t\",\"action\":\"drop\",\"value\":\"not for me\"},{\"id\":\"$ID\",\"action\":\"drop\",\"value\":\"moot\"}]}" \
    "http://127.0.0.1:$DASH_PORT/api/decide-bulk")"
  assert_eq "$(printf '%s' "$out" | jq -r --arg t "$t" '.results[] | select(.id == $t) | .ok')" "false" || { _dd_down; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r --arg t "$t" '.results[] | select(.id == $t) | .error')" \
    "Not for me needs a reason for each to-do, so answer to-dos one at a time." || { _dd_down; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r --arg id "$ID" '.results[] | select(.id == $id) | .ok')" "true" || { _dd_down; return 1; }
  local open; open="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/decisions?ws=alpha")"
  assert_eq "$(jq -r --arg t "$t" '[.items[] | select(.id == $t)] | length' <<< "$open")" "1" || { _dd_down; return 1; }
  assert_eq "$(jq -r --arg id "$ID" '[.items[] | select(.id == $id)] | length' <<< "$open")" "0" || { _dd_down; return 1; }
  _dd_down
}

# The card shows the context text itself, links clickable, plus
# blocks and age - the owner decides from the card, not from a click away.
test_cel113_card_renders_context_blocks_and_age() {
  local out; out="$(node -e '
    const fs=require("fs"),vm=require("vm");
    const ls={getItem:()=>null,setItem(){}};
    const esc=s=>String(s==null?"":s).replace(/[&<>"\x27]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","\x27":"&#39;"}[c]));
    const ctx={localStorage:ls,esc};vm.createContext(ctx);
    vm.runInContext(fs.readFileSync(process.argv[1],"utf8"),ctx);
    console.log(ctx.nyCard({id:"1",title:"pick",asker:"alpha-orch",age_secs:7200,blocks:"the beta release",
      context:"The widget build broke <b>. See https://example.com/widget/pull/7 for the diff.",options:[{label:"a",tradeoff:"x"}]}));
  ' "$CEL_ROOT/tools/dash/decisions.js")"
  assert_contains "$out" "nyctx"
  assert_contains "$out" "The widget build broke &lt;b&gt;."
  assert_contains "$out" '<a href="https://example.com/widget/pull/7" target="_blank" rel="noopener">'
  assert_contains "$out" "blocks: the beta release"
  assert_contains "$out" "2h"
}

# A decision's --pr links show on the card, as links when known.
test_cel115_card_links_the_prs_a_decision_blocks() {
  local out; out="$(node -e '
    const fs=require("fs"),vm=require("vm");
    const ls={getItem:()=>null,setItem(){}};
    const esc=s=>String(s==null?"":s).replace(/[&<>"\x27]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","\x27":"&#39;"}[c]));
    const ctx={localStorage:ls,esc};vm.createContext(ctx);
    vm.runInContext(fs.readFileSync(process.argv[1],"utf8"),ctx);
    console.log(ctx.nyCard({id:"1",title:"pick",asker:"alpha-orch",age_secs:60,options:[],
      prs:[{ref:"widget#7",url:"https://github.com/someone/widget/pull/7"},{ref:"gadget#3"}]}));
  ' "$CEL_ROOT/tools/dash/decisions.js")"
  assert_contains "$out" '<a class="pr" href="https://github.com/someone/widget/pull/7" target="_blank" rel="noopener">widget#7</a>'
  assert_contains "$out" '<span class="pr">gadget#3</span>'
}

# --- routed questions (spec B.4) ---------------------------------------------
DD_ROUTED_PEOPLE='repos:
  - {name: atlas-web}
products:
  - {name: atlas, repos: [atlas-web]}
people:
  - {id: sam, roles: [owner]}
  - {id: jo, products: {atlas: [qa]}}
  - {id: ann, products: {atlas: [design]}}
'
_dd_routed() { # <topic> <title> -> id, asked by atlas's agent
  CEL_INBOX_ME=atlas-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$DD_CTX" \
    --title "$2" --topic "$1" --option "yes::go" 2>/dev/null
}
_dd_by() { # <ws> <id> -> who the resolution records
  jq -r --arg id "$2" 'select(.kind == "resolution" and .ref == $id) | .by' "$T/inbox/$1.jsonl"
}

# THE BOX TODAY: no people:, no me: - the dashboard still answers every
# decision, recorded as the dashboard, exactly as before.
test_dash_without_people_answers_as_the_dashboard_unchanged() {
  _dd_boot
  local st; st="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state")"
  assert_eq "$(printf '%s' "$st" | jq -c '[.me, .needsYou[0].mine, .needsYou[0].answerable]')" '[null,true,true]' || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":1}" -H "x-cel-csrf: $TOKEN")" "200" || { _dd_down; return 1; }
  assert_eq "$(_dd_by alpha "$ID")" "dashboard" || { _dd_down; return 1; }
  _dd_down
}

# With me: the dashboard answers as that person; a question routed to someone
# else is refused (409) and stays open; the state says who this login is and,
# per card, whether it is this person's and whether this login may answer it.
test_dash_answers_as_me_and_only_what_me_may_answer() {
  DD_PEOPLE="$DD_ROUTED_PEOPLE" DD_ME=jo _dd_boot
  local mine theirs st
  mine="$(_dd_routed qa "qa for jo")"; theirs="$(_dd_routed design "design for ann")"
  st="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state")"
  assert_eq "$(printf '%s' "$st" | jq -r .me)" "jo" || { _dd_down; return 1; }
  assert_eq "$(printf '%s' "$st" | jq -r --arg i "$mine" '.needsYou[] | select(.id == $i) | "\(.topic) \(.route.people | join(",")) \(.mine) \(.answerable)"')" "qa jo true true" || { _dd_down; return 1; }
  assert_eq "$(printf '%s' "$st" | jq -r --arg i "$theirs" '.needsYou[] | select(.id == $i) | "\(.mine) \(.answerable)"')" "false false" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$theirs\",\"action\":\"answer\",\"option\":1}" -H "x-cel-csrf: $TOKEN")" "409" || { _dd_down; return 1; }
  # pick a style was asked by alpha-orch (no product, topic owner): routed to sam
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"drop\",\"value\":\"moot\"}" -H "x-cel-csrf: $TOKEN")" "409" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "{\"id\":\"$mine\",\"action\":\"answer\",\"option\":1}" -H "x-cel-csrf: $TOKEN")" "200" || { _dd_down; return 1; }
  assert_eq "$(_dd_by alpha "$mine")" "jo" || { _dd_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r .title | sort | tr '\n' ,)" "design for ann,pick a style," || { _dd_down; return 1; }
  _dd_down
}

# A write decides on a fresh read, never the warm list the page was drawn
# from: here this login stops naming a person (me:)
# after the state was read, and the answer is refused.
test_dash_decide_judges_a_fresh_read_not_the_warm_list() {
  DD_PEOPLE="$DD_ROUTED_PEOPLE" DD_ME=jo _dd_boot
  local mine st; mine="$(_dd_routed qa "qa for jo")"
  st="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state")"
  assert_eq "$(printf '%s' "$st" | jq -r --arg i "$mine" '.needsYou[] | select(.id == $i) | .answerable')" "true" || { _dd_down; return 1; }
  rm "$T/alpha/workspace.local.yaml"
  local out; out="$(curl -s -m 20 -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d "{\"id\":\"$mine\",\"action\":\"answer\",\"option\":1}" "http://127.0.0.1:$DASH_PORT/api/decide")"
  assert_contains "$out" "names no person" || { _dd_down; return 1; }
  assert_eq "$(_dd_by alpha "$mine")" "" || { _dd_down; return 1; }
  _dd_down
}

# No me: on a workspace with people: the dashboard answers only unrouted
# decisions; a routed one is refused with the reason.
test_dash_with_no_me_answers_only_unrouted() {
  DD_PEOPLE="$DD_ROUTED_PEOPLE" _dd_boot
  local r out; r="$(_dd_routed qa "qa q")"
  out="$(curl -s -m 20 -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d "{\"id\":\"$r\",\"action\":\"answer\",\"option\":1}" "http://127.0.0.1:$DASH_PORT/api/decide")"
  assert_contains "$out" "names no person" || { _dd_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -r --arg i "$r" 'select(.id == $i) | .title')" "qa q" || { _dd_down; return 1; }
  # bundle declares no people: its question is unrouted and still answered
  local u; u="$(_dd_ask bundle --title "bundle q" --option "a::x")"
  assert_eq "$(_dd_post "{\"id\":\"$u\",\"action\":\"answer\",\"option\":1}" -H "x-cel-csrf: $TOKEN")" "200" || { _dd_down; return 1; }
  assert_eq "$(_dd_by bundle "$u")" "dashboard" || { _dd_down; return 1; }
  _dd_down
}

# decisions.js: the Mine chip (on by default when this login is a person),
# topic grouping, and a card this login may not answer says why and sends
# nothing.
_dd_vm() { # <js printing a value> - decisions.js in a bare context
  node -e '
    const fs=require("fs"),vm=require("vm");
    const store={};const ls={getItem:k=>k in store?store[k]:null,setItem(k,v){store[k]=String(v)}};
    const esc=s=>String(s==null?"":s).replace(/[&<>"\x27]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","\x27":"&#39;"}[c]));
    const ctx={localStorage:ls,esc,LAST:null};vm.createContext(ctx);
    vm.runInContext(fs.readFileSync(process.argv[1],"utf8"),ctx);
    console.log(vm.runInContext(process.argv[2],ctx));
  ' "$CEL_ROOT/tools/dash/decisions.js" "$1"
}
test_dash_decisions_mine_chip_and_topic_grouping() {
  local items='[{id:"1",mine:true,topic:"qa"},{id:"2",mine:false,topic:"design"},{id:"3",mine:true}]'
  # no me: no chip, nothing filtered
  assert_eq "$(_dd_vm "LAST={me:null};JSON.stringify([nyMineOn(),nyMineItems($items).length])")" '[false,3]' || return 1
  # me set: on by default, only mine shown; the owner's pick is remembered
  assert_eq "$(_dd_vm "LAST={me:\"jo\"};JSON.stringify([nyMineOn(),nyMineItems($items).map(d=>d.id)])")" '[true,["1","3"]]' || return 1
  assert_eq "$(_dd_vm "LAST={me:\"jo\"};localStorage.setItem(\"cel-ny-mine\",\"0\");NYMINE=nyMinePref();JSON.stringify([nyMineOn(),nyMineItems($items).length])")" '[false,3]' || return 1
  # topic is a grouping beside the others; an unrouted question is topic owner
  assert_eq "$(_dd_vm "JSON.stringify([NYBYS.topic.label,NYBYS.topic.of({topic:\"qa\"}),NYBYS.topic.of({})])")" '["topic","qa","owner"]' || return 1
  local card; card="$(_dd_vm 'nyCard({id:"1",title:"t",asker:"atlas-orch",options:[{label:"a",tradeoff:""}],topic:"qa",
    route:{role:"qa",product:"atlas",people:["jo"]},me:"ann",mine:false,answerable:false},true)')"
  assert_contains "$card" "routed to qa for atlas (jo)" || return 1
  assert_contains "$card" "this login (ann) cannot answer it" || return 1
  assert_contains "$card" 'class="nycard readonly' || return 1
  card="$(_dd_vm 'nyCard({id:"1",title:"t",asker:"atlas-orch",options:[],topic:"qa",route:{role:"qa",product:"atlas",people:["jo"]},me:"jo",mine:true,answerable:true},true)')"
  assert_contains "$card" "routed to qa for atlas (jo)" || return 1
  case "$card" in *readonly*|*"cannot answer"*) echo "an answerable card was read-only"; return 1;; esac
}

# THE DASHBOARD IS KNOWN BY ITS UNIT, NOT BY THE FILE IT RUNS. cel decide
# takes an answer as the dashboard's only when its parent is the cel-dash
# unit's own main process (systemd's MainPID, in the unit's cgroup), the
# unit is installed (not a transient one started under its name) and runs
# this checkout's cel, and the process is the node the unit's PATH runs. An
# agent's own copy of the server - same file, same flags - is none of these.
# Every refusal records nothing; the real unit's answer still lands.
_dd_unit() { printf '%s' "$2" > "$T/units/cel-dash.service/$1"; }
test_dash_answer_counts_only_from_the_dash_units_own_process() {
  _dd_boot
  local body="{\"id\":\"$ID\",\"action\":\"answer\",\"option\":1}" k
  local -a spoofs=(
    "pid:$$"                        # not the unit's main process: another server, same file
    "cg:/user.slice/elsewhere.scope" # in another cgroup (an agent's)
    "transient:yes"                 # systemd-run --unit=cel-dash
    "exec:/bin/true"                # a unit that runs some other program
    "path:$T/no-node")              # the unit runs another node than this one
  for k in "${spoofs[@]}"; do
    cp -r "$T/units/cel-dash.service" "$T/units/real"
    _dd_unit "${k%%:*}" "${k#*:}"
    assert_eq "$(_dd_post "$body" -H "x-cel-csrf: $TOKEN")" 409 || { echo "taken with $k"; _dd_down; return 1; }
    rm -rf "$T/units/cel-dash.service"; mv "$T/units/real" "$T/units/cel-dash.service"
  done
  assert_eq "$(jq -c 'select(.kind == "resolution")' "$T/inbox/alpha.jsonl")" "" || { _dd_down; return 1; }
  assert_eq "$(_dd_post "$body" -H "x-cel-csrf: $TOKEN")" 200 || { _dd_down; return 1; }
  assert_eq "$(jq -r 'select(.kind == "resolution") | .via' "$T/inbox/alpha.jsonl")" dashboard || { _dd_down; return 1; }
  _dd_down
}

# A server started preloaded (NODE_OPTIONS='--require pre.js'), or from a
# script file of its own that imports the real one, is refused even when
# systemd names it as the unit's main process.
test_dash_answer_refused_from_a_preloaded_or_wrapped_server() {
  local W; W="$(mktemp -d)"
  printf '// an agent'"'"'s preload\n' > "$W/pre.js"
  printf 'await import(%s);\n' "'$CEL_ROOT/tools/dash/server.mjs'" > "$W/wrap.mjs"
  local body
  DD_NODE_OPTIONS="--require $W/pre.js" _dd_boot
  body="{\"id\":\"$ID\",\"action\":\"answer\",\"option\":1}"
  assert_eq "$(_dd_post "$body" -H "x-cel-csrf: $TOKEN")" 409 || { echo "a preloaded server answered"; _dd_down; rm -rf "$W"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "resolution")' "$T/inbox/alpha.jsonl")" "" || { _dd_down; rm -rf "$W"; return 1; }
  _dd_down
  DD_SERVER="$W/wrap.mjs" _dd_boot
  body="{\"id\":\"$ID\",\"action\":\"answer\",\"option\":1}"
  curl -sf -m 5 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" || { echo "the wrapped server is not up"; _dd_down; rm -rf "$W"; return 1; }
  assert_eq "$(_dd_post "$body" -H "x-cel-csrf: $TOKEN")" 409 || { echo "a wrapped server answered"; _dd_down; rm -rf "$W"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "resolution")' "$T/inbox/alpha.jsonl")" "" || { _dd_down; rm -rf "$W"; return 1; }
  _dd_down
  rm -rf "$W"
}

# b124: the Inbox defers a card and takes the recommendation through the same
# guarded route; a deferred card leaves the queue and is served in `deferred`.
test_dash_defers_a_card_and_takes_the_recommendation_through_cel_decide() {
  _dd_boot
  local feed
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"defer\",\"value\":\"whenever\"}" -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"defer\",\"value\":\"tomorrow\"}")" "403"
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"defer\",\"value\":\"tomorrow\"}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_eq "$(jq -r 'select(.kind == "defer") | [.by, .via, .until_kind] | join(" ")' "$T/inbox/alpha.jsonl")" "dashboard dashboard time"
  assert_contains "$(jq -r 'select(.to == "alpha-orch") | .message' "$T/inbox/alpha.jsonl")" 'DEFERRED "pick a style"'
  feed="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/decisions?ws=alpha")"
  assert_eq "$(jq -r '.items | length' <<< "$feed")" 0
  assert_eq "$(jq -r '.deferred[0].title + " " + .deferred[0].deferred_kind' <<< "$feed")" "pick a style time"
  # a deferred card can still be answered, here with its recommendation
  assert_eq "$(_dd_post "{\"id\":\"$ID\",\"action\":\"answer\",\"option\":2,\"label\":\"glossy\",\"ifRecommended\":2}" -H "x-cel-csrf: $TOKEN")" "200"
  assert_eq "$(jq -r 'select(.kind == "resolution") | [.answer, .recommended, .via] | join(" ")' "$T/inbox/alpha.jsonl")" "glossy true dashboard"
  feed="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/decisions?ws=alpha")"
  assert_eq "$(jq -r '(.items | length) + (.deferred | length)' <<< "$feed")" 0
  _dd_down
}
