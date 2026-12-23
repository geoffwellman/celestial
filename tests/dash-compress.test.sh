# shellcheck shell=bash
# The dashboard's own responses are compressed when the client asks (b108): the feeds (/api/v2/*, /api/state) and the
# app's text files. A response is decoded back to the bytes the server would have sent without compression.
source "$CEL_ROOT/tests/lib/dash-v2-helpers.sh"

# 40 decisions make the decisions feed well past the 1 KB floor a response must clear to be compressed
_v2_bulk_decisions() {
  local i
  for i in $(seq 1 40); do
    printf '{"id":"10000000000000%05d","ts":"%s","to":"owner","from":"alpha-orch","kind":"decision","title":"pick style number %s with a long title to carry bytes","options":[{"label":"glossy","tradeoff":"pretty"},{"label":"flat","tradeoff":"quick"}]}\n' \
      "$i" "$(_v2_ago $((3000 + i)))" "$i" >> "$T/inbox/alpha.jsonl"
  done
}

test_v2_feed_is_compressed_when_the_client_asks_and_decodes_to_the_plain_answer() {
  _v2_boot; _v2_bulk_decisions
  local url plain
  url="$(_v2_url 'decisions?ws=alpha')"
  plain="$(curl -s -m 20 "$url" | wc -c)"
  curl -s -m 20 -D "$T/br.h" -o "$T/br.b" -H 'Accept-Encoding: br, gzip' "$url"
  assert_contains "$(tr -d '\r' < "$T/br.h" | tr 'A-Z' 'a-z')" "content-encoding: br"
  assert_contains "$(tr -d '\r' < "$T/br.h" | tr 'A-Z' 'a-z')" "vary: accept-encoding"
  assert_eq "$(curl -s -m 20 --compressed "$url" | wc -c)" "$plain"
  assert_eq "$(curl -s -m 20 --compressed "$url" | cmp - <(curl -s -m 20 "$url") && echo same)" "same"
  _v2_down
}

test_v2_feed_falls_back_to_gzip_and_stays_plain_when_asked_for_neither() {
  _v2_boot; _v2_bulk_decisions
  local url
  url="$(_v2_url 'decisions?ws=alpha')"
  curl -s -m 20 -D "$T/gz.h" -o /dev/null -H 'Accept-Encoding: gzip' "$url"
  assert_contains "$(tr -d '\r' < "$T/gz.h" | tr 'A-Z' 'a-z')" "content-encoding: gzip"
  curl -s -m 20 -D "$T/none.h" -o /dev/null "$url"
  assert_eq "$(tr -d '\r' < "$T/none.h" | grep -ci '^content-encoding')" "0"
  _v2_down
}

# The skills answer is the same bytes from one ask to the next while its read is unchanged (b108): the envelope's time is the
# time it was made, not the time it was asked for, so an unchanged list is not a new body to compress.
test_v2_skills_answer_is_the_same_bytes_from_one_ask_to_the_next() {
  # the list is re-read every SKILLS_TTL: a longer one here, so the two asks below are asks of one read
  CEL_DASH_SKILLS_TTL_MS=600000 _v2_boot
  local i a b
  for i in $(seq 1 40); do
    [ "$(_v2_get "$(_v2_url skills)" | jq '.loading | length')" = 0 ] && break
    sleep 0.25
  done
  a="$(_v2_get "$(_v2_url skills)")"
  sleep 0.05
  b="$(_v2_get "$(_v2_url skills)")"
  assert_eq "$a" "$b"
  _v2_down
}

test_v2_app_files_are_compressed_and_hashed_files_cache_forever() {
  _v2_boot
  local js name
  name="$(basename "$(ls "$CEL_ROOT"/tools/dash/app/dist/assets/index-*.js | head -1)")"
  curl -s -m 20 -D "$T/js.h" -o "$T/js.b" -H 'Accept-Encoding: br' "http://127.0.0.1:$DASH_PORT/assets/$name"
  assert_contains "$(tr -d '\r' < "$T/js.h" | tr 'A-Z' 'a-z')" "content-encoding: br"
  assert_contains "$(tr -d '\r' < "$T/js.h" | tr 'A-Z' 'a-z')" "cache-control: public, max-age=31536000, immutable"
  curl -s -m 20 --compressed -o "$T/js.plain" -H 'Accept-Encoding: br' "http://127.0.0.1:$DASH_PORT/assets/$name"
  assert_eq "$(cmp -s "$T/js.plain" "$CEL_ROOT/tools/dash/app/dist/assets/$name" && echo same)" "same"
  _v2_down
}

test_v2_live_stream_is_never_compressed() {
  _v2_boot
  curl -s -N -m 2 -D "$T/live.h" -o /dev/null -H 'Accept-Encoding: br, gzip' "http://127.0.0.1:$DASH_PORT/api/v2/live?ws=alpha" || true
  local h; h="$(tr -d '\r' < "$T/live.h" | tr 'A-Z' 'a-z')"
  assert_contains "$h" "content-type: text/event-stream"
  assert_eq "$(printf '%s' "$h" | grep -c '^content-encoding')" "0"
  _v2_down
}

# The rules the module keeps on its own, asserted on fake requests and responses: a picture or a stream is never
# compressed, a small body is not, an unchanged body is compressed once however often it is sent.
test_compress_rules_pictures_streams_small_bodies_and_compress_once() {
  local out
  out="$(node "$CEL_ROOT/tests/lib/dash-compress-unit.mjs" 2>&1)" || { echo "$out"; return 1; }
  assert_eq "$out" "ok"
}
