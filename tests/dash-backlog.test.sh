# shellcheck shell=bash
# The dashboard's Backlog screen acts through the real `cel backlog`: rank, sign off and drop one item
# each, behind the dashboard's Host and CSRF guard, and cel alone says who may (the lead seat: the owner, or
# a person who holds product-lead for the product).
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)

_db_boot() { # [people yaml]
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/inbox" "$T/home"
  printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[],\"workspaces\":[],\"panes\":[]}}'" > "$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$T/bin/gh"
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'name: alpha\nproducts:\n  - name: shop\n    repos: [web]\nrepos:\n  - name: web\n    url: git@github.com:someone/web.git\n' > "$T/alpha/workspace.yaml"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
  # three items, written as the owner at his own shell (no people: yet, or the person named below)
  printf -- '- {text: "it works", evidence: "test works"}\n' > "$T/crit.yaml"
  local t; for t in "first" "second" "third"; do
    ( cd "$T/alpha" && "$CEL_ROOT/bin/cel" backlog add --title "$t" --acceptance-file "$T/crit.yaml" --product shop >/dev/null 2>&1 ) \
      || { echo "could not add $t"; return 1; }
  done
  # the people come after the items: with people: declared, a login with no me: is not the owner
  printf '%s' "${1:-}" >> "$T/alpha/workspace.yaml"
  trap '_db_down' EXIT
  # the dashboard's role: none (the owner's) unless a test names an agent's for its launch only; seeding above is the owner's
  local cfg="{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}"
  if [ -n "${DB_DASH_ROLE:-}" ]; then CEL_ROLE="$DB_DASH_ROLE" CEL_PRODUCT=shop _dash_launch "$T/dash.log" "$cfg" "$T/bin:$PATH"
  else _dash_launch "$T/dash.log" "$cfg" "$T/bin:$PATH"; fi || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
_db_down() {
  _dash_stop_group "${DASH_PID:-}"
  DASH_PID=""; if [ -n "${T:-}" ]; then rm -rf "$T"; fi; T=""; trap - EXIT
}
_db_post() { # <body> [extra curl args...] -> "<code> <text>"
  local b="$1"; shift
  curl -s -m 30 -w ' %{http_code}' -X POST -H 'content-type: application/json' "$@" \
    -d "$b" "http://127.0.0.1:$DASH_PORT/api/v2/backlog/act"
}
_db_item() { ( cd "$T/alpha" && "$CEL_ROOT/bin/cel" backlog show "$1" --product shop --json 2>/dev/null ); }

test_dash_backlog_ranks_signs_off_and_drops_through_cel_backlog() {
  _db_boot || return 1
  local out
  # the guard: no token, no write
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b3","action":"rank","rank":1}')"
  assert_contains "$out" "403" || { _db_down; return 1; }
  assert_eq "$(_db_item b3 | jq -r .rank)" 3 || { _db_down; return 1; }
  # rank: b3 goes first
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b3","action":"rank","rank":1}' -H "x-cel-csrf: $TOKEN")"
  assert_eq "$out" "ok 200" || { echo "$out"; _db_down; return 1; }
  assert_eq "$(_db_item b3 | jq -r .rank)" 1 || { _db_down; return 1; }
  assert_eq "$(_db_item b1 | jq -r .rank)" 2 || { _db_down; return 1; }
  # sign off b1: proposed -> ready, by the owner
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b1","action":"ready"}' -H "x-cel-csrf: $TOKEN")"
  assert_eq "$out" "ok 200" || { echo "$out"; _db_down; return 1; }
  assert_eq "$(_db_item b1 | jq -r '[.status, .ready.by] | join(" ")')" "ready owner" || { _db_down; return 1; }
  # the served feed shows it at once, in rank order
  local feed; feed="$(curl -sf -m 30 "http://127.0.0.1:$DASH_PORT/api/v2/backlog?ws=alpha")"
  assert_eq "$(jq -r '[.items[] | .id + ":" + .status] | join(",")' <<< "$feed")" "b3:proposed,b1:ready,b2:proposed" || { echo "$feed"; _db_down; return 1; }
  # drop needs its reason, and says it
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b2","action":"drop","why":""}' -H "x-cel-csrf: $TOKEN")"
  assert_contains "$out" "400" || { _db_down; return 1; }
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b2","action":"drop","why":"not now"}' -H "x-cel-csrf: $TOKEN")"
  assert_eq "$out" "ok 200" || { echo "$out"; _db_down; return 1; }
  assert_eq "$(_db_item b2 | jq -r .status)" dropped || { _db_down; return 1; }
  # a verb the screen does not have, a bad id and a bad rank are refused before cel is asked
  assert_contains "$(_db_post '{"ws":"alpha","product":"shop","id":"b1","action":"accept"}' -H "x-cel-csrf: $TOKEN")" "400" || { _db_down; return 1; }
  assert_contains "$(_db_post '{"ws":"alpha","product":"shop","id":"b1; rm","action":"ready"}' -H "x-cel-csrf: $TOKEN")" "400" || { _db_down; return 1; }
  assert_contains "$(_db_post '{"ws":"alpha","product":"shop","id":"b1","action":"rank","rank":0}' -H "x-cel-csrf: $TOKEN")" "400" || { _db_down; return 1; }
  # cel's own refusal comes back in its words: b1 is ready, so it cannot be signed off again
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b1","action":"ready"}' -H "x-cel-csrf: $TOKEN")"
  assert_contains "$out" "409" || { echo "$out"; _db_down; return 1; }
  assert_contains "$out" "b1 is ready" || { echo "$out"; _db_down; return 1; }
  _db_down
}

test_dash_backlog_is_refused_for_a_person_without_product_lead() {
  _db_boot 'people:
  - id: sam
    login: sam-example
    roles: [owner]
  - id: jo
    login: jo-example
    products: {shop: [qa]}
  - id: ann
    login: ann-example
    products: {shop: [product-lead]}
' || return 1
  local out
  printf 'me: jo\n' > "$T/alpha/workspace.local.yaml"
  for body in '{"ws":"alpha","product":"shop","id":"b1","action":"ready"}' \
              '{"ws":"alpha","product":"shop","id":"b1","action":"rank","rank":2}' \
              '{"ws":"alpha","product":"shop","id":"b1","action":"drop","why":"nope"}'; do
    out="$(_db_post "$body" -H "x-cel-csrf: $TOKEN")"
    assert_contains "$out" "403" || { echo "$out"; _db_down; return 1; }
    assert_contains "$out" "jo holds neither product-lead for shop nor owner" || { echo "$out"; _db_down; return 1; }
  done
  assert_eq "$(_db_item b1 | jq -r '[.status, .rank] | join(" ")')" "proposed 1" || { _db_down; return 1; }
  # the person who holds product-lead may, and is recorded by name; an owner too
  printf 'me: ann\n' > "$T/alpha/workspace.local.yaml"
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b1","action":"ready"}' -H "x-cel-csrf: $TOKEN")"
  assert_eq "$out" "ok 200" || { echo "$out"; _db_down; return 1; }
  assert_eq "$(_db_item b1 | jq -r .ready.by)" ann || { _db_down; return 1; }
  printf 'me: sam\n' > "$T/alpha/workspace.local.yaml"
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b2","action":"ready"}' -H "x-cel-csrf: $TOKEN")"
  assert_eq "$out" "ok 200" || { echo "$out"; _db_down; return 1; }
  assert_eq "$(_db_item b2 | jq -r .ready.by)" "sam (owner)" || { _db_down; return 1; }
  _db_down
}

# A dashboard a product's lead agent started changes no backlog: cel would take that agent's writes, so the dashboard
# refuses them as Land all approved is refused there, the item untouched.
test_dash_backlog_act_is_refused_from_an_agent_dashboard() {
  DB_DASH_ROLE=lead _db_boot || return 1
  local out
  out="$(_db_post '{"ws":"alpha","product":"shop","id":"b1","action":"rank","rank":2}' -H "x-cel-csrf: $TOKEN")"
  assert_contains "$out" "403" || { echo "$out"; _db_down; return 1; }
  assert_contains "$out" "a backlog change is the owner's, and this dashboard is an agent's (CEL_ROLE=lead) - nothing changed" || { echo "$out"; _db_down; return 1; }
  assert_eq "$(unset CEL_ROLE; _db_item b1 | jq -r '[.status, .rank] | join(" ")')" "proposed 1" || { _db_down; return 1; }
  _db_down
}

# b237: the page reads through the real cel. A product whose file cannot be read is named on the page, its items are not shown
# as read, and its open and archived items come back within 5 s of the file being mended, with no restart. The poll below is the
# page's own read (GET /api/v2/backlog and its archived part); the five seconds bound the wait for the server to see the change.
_BL_TOOLS_REPO='  - name: tools
    url: git@github.com:someone/tools.git
'
_db_wait() { # <path> <jq condition over the answer> -> the milliseconds it took; fails past 5 s, saying what it last saw
  local start now f
  start="$(date +%s%N)"
  while :; do
    f="$(curl -sf -m 30 "http://127.0.0.1:$DASH_PORT$1")"
    if jq -e "$2" <<<"$f" >/dev/null 2>&1; then now="$(date +%s%N)"; printf '%s\n' "$(( (now - start) / 1000000 ))"; return 0; fi
    now="$(date +%s%N)"
    if [ $(( (now - start) / 1000000 )) -ge 5000 ]; then echo "not within 5 s: $1 last said $(jq -c '{u: .unreadable, i: [.items[]? | .product + "/" + .id]}' <<<"$f" 2>/dev/null || echo "$f")" >&2; return 1; fi
    sleep 0.2
  done
}
# the first read of the workspace, untimed: the five seconds bound a change the server must see, not a cold read on a busy box
_db_settle() {
  local i f
  for i in $(seq 1 150); do
    f="$(curl -sf -m 30 "http://127.0.0.1:$DASH_PORT/api/v2/backlog?ws=alpha")" || return 1
    [ "$(jq '.loading | length' <<<"$f")" = 0 ] && return 0
    sleep 0.2
  done
  return 1
}
_db_tools_item() { ( cd "$T/alpha" && "$CEL_ROOT/bin/cel" backlog add --title "tools open" --product tools >/dev/null 2>&1 ); }
_db_archive_b1() { # shop's b1 in its archive: b2 and b3 stay open
  ( cd "$T/alpha" && "$CEL_ROOT/bin/cel" backlog drop b1 --product shop --why "not now" >/dev/null 2>&1 \
    && "$CEL_ROOT/bin/cel" backlog archive --older-than 0d --product shop >/dev/null 2>&1 )
}
_BL_SHOP_BACK='.unreadable == [] and ([.items[] | select(.product == "shop" and (.archived | not)) | .id] | sort == ["b2", "b3"])'
_BL_B1_ARCHIVED='[.items[] | .product + "/" + .id] | index("shop/b1") != null'

test_dash_backlog_names_a_product_broken_before_the_first_read_and_shows_it_once_mended() {
  _db_boot "$_BL_TOOLS_REPO" || return 1
  _db_tools_item && _db_archive_b1 || { _db_down; return 1; }
  local f="$T/alpha/.cel/products/shop/backlog.yaml" good="$T/shop.good"
  cp "$f" "$good"
  printf 'items: [\n' > "$f"                       # broken before the first read; the cache still holds shop's items
  _db_settle || { _db_down; return 1; }
  _db_wait /api/v2/backlog?ws=alpha '.unreadable == [{"ws":"alpha","product":"shop","part":"backlog"}] and ([.items[] | .product + "/" + .id] == ["tools/b1"])' >/dev/null \
    || { _db_down; return 1; }
  local feed; feed="$(curl -sf -m 30 "http://127.0.0.1:$DASH_PORT/api/v2/backlog?ws=alpha")"
  assert_eq "$(jq -r '.products[] | select(.name == "shop") | .state' <<<"$feed")" unavailable || { echo "$feed"; _db_down; return 1; }
  assert_eq "$(jq -r '.products[] | select(.name == "tools") | .state' <<<"$feed")" read || { _db_down; return 1; }
  cp "$good" "$f"                                  # mended: the open items and the archived one are back
  _db_wait /api/v2/backlog?ws=alpha "$_BL_SHOP_BACK" >/dev/null || { _db_down; return 1; }
  _db_wait "/api/v2/backlog/list?ws=alpha&part=archived" "$_BL_B1_ARCHIVED" >/dev/null || { _db_down; return 1; }
  _db_down
}

test_dash_backlog_names_a_product_broken_after_the_first_read_and_shows_it_once_mended() {
  _db_boot "$_BL_TOOLS_REPO" || return 1
  _db_tools_item && _db_archive_b1 || { _db_down; return 1; }
  local f="$T/alpha/.cel/products/shop/backlog.yaml" good="$T/shop.good"
  _db_settle || { _db_down; return 1; }
  _db_wait /api/v2/backlog?ws=alpha "$_BL_SHOP_BACK" >/dev/null || { _db_down; return 1; }
  cp "$f" "$good"
  printf 'items: [\n' > "$f"                       # broken after the first read
  _db_wait /api/v2/backlog?ws=alpha '.unreadable == [{"ws":"alpha","product":"shop","part":"backlog"}] and ([.items[] | select(.product == "shop")] | length == 0)' >/dev/null \
    || { _db_down; return 1; }
  cp "$good" "$f"                                  # mended: the open items and the archived one are back
  _db_wait /api/v2/backlog?ws=alpha "$_BL_SHOP_BACK" >/dev/null || { _db_down; return 1; }
  _db_wait "/api/v2/backlog/list?ws=alpha&part=archived" "$_BL_B1_ARCHIVED" >/dev/null || { _db_down; return 1; }
  _db_down
}

# A read that failed once, with no file changed since, does not hide the product for good: cel is asked again after the retry
# time (a minute; short here), and no file has to move for it.
test_dash_backlog_a_fault_that_passes_gives_the_product_back_with_no_file_changed() {
  export CEL_DASH_DEGRADED_RETRY_MS=200
  _db_boot "$_BL_TOOLS_REPO" || return 1
  _db_tools_item && _db_archive_b1 || { _db_down; return 1; }
  # the yq cel reads a product's file with, failing on shop's working file while $T/fault is there
  printf '#!/usr/bin/env bash\n[ ! -e "%s/fault" ] || case " $* " in *"/products/shop/backlog.yaml "*) exit 1 ;; esac\nexec "%s" "$@"\n' \
    "$T" "$(command -v yq)" > "$T/yq"; chmod +x "$T/yq"; mv "$T/yq" "$T/bin/yq"
  _db_settle || { _db_down; return 1; }
  : > "$T/fault"; touch "$T/alpha/.cel/products/shop/backlog.yaml"
  _db_wait /api/v2/backlog?ws=alpha '.unreadable == [{"ws":"alpha","product":"shop","part":"backlog"}]' >/dev/null || { _db_down; return 1; }
  rm "$T/fault"
  _db_wait /api/v2/backlog?ws=alpha "$_BL_SHOP_BACK" >/dev/null || { _db_down; return 1; }
  _db_wait "/api/v2/backlog/list?ws=alpha&part=archived" "$_BL_B1_ARCHIVED" >/dev/null || { _db_down; return 1; }
  _db_down
}

test_dash_backlog_names_a_product_whose_archive_cannot_be_read_and_shows_it_once_mended() {
  _db_boot "$_BL_TOOLS_REPO" || return 1
  _db_tools_item && _db_archive_b1 || { _db_down; return 1; }
  local a="$T/alpha/.cel/products/shop/backlog.archive.yaml" good="$T/shop.archive.good"
  cp "$a" "$good"
  printf 'items: [\n' > "$a"                       # broken before the first read
  _db_settle || { _db_down; return 1; }
  assert_eq "$(curl -sf "http://127.0.0.1:$DASH_PORT/api/v2/backlog?ws=alpha" | jq -c '.unreadable')" '[{"ws":"alpha","product":"shop","part":"archive"}]' || { _db_down; return 1; }
  cp "$good" "$a"                                  # mended
  _db_wait /api/v2/backlog?ws=alpha '.unreadable == []' >/dev/null || { _db_down; return 1; }
  _db_wait "/api/v2/backlog/list?ws=alpha&part=archived" "$_BL_B1_ARCHIVED" >/dev/null || { _db_down; return 1; }
  _db_down
}
