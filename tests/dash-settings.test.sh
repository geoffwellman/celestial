# shellcheck shell=bash
# The Settings screen's routes (/api/v2/settings and the POST
# /api/v2/settings/check and /save): run through the real server and the real
# cel verb on a temp HOME, nothing from the live box. The feed is cel's, a
# value is checked and written by cel in its own words, a POST needs the
# dashboard's control token, a dashboard an agent started refuses a save, and
# no secret value reaches the browser.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"

_ds_boot() { # [env assignments for the server...]
  T="$(mktemp -d)"
  mkdir -p "$T/alpha" "$T/home/.local/share/cel" "$T/dash-state"
  printf 'name: alpha\nservices:\n  - {name: gadget, health_auth: "Bearer PLANTED-HEALTH"}\nproducts:\n  - {name: widget, repos: []}\n' > "$T/alpha/workspace.yaml"
  printf 'GADGET_KEY=PLANTED-ENVLOCAL\n' > "$T/alpha/env.local"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'classifier:\n  key: PLANTED-CLASSIFIER\nbox:\n  min_available_mb: 4000\n' > "$T/config.yaml"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_CONFIG_FILE="$T/config.yaml" CEL_DASH_STATE_DIR="$T/dash-state" \
    CEL_MANIFEST="$CEL_ROOT/agents.yaml" CEL_MANIFEST_CACHE="$T/cache" CEL_DECIDE_TTY=1 CEL_DASH_SETTINGS_TTL_MS=1 DAYTONA_API_KEY=PLANTED-DAYTONA
  trap '_ds_down' EXIT
  [ $# -eq 0 ] || export "$@"
  CEL_DASH_CEL="$CEL_ROOT/bin/cel" _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" \
    "$PATH" || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
_ds_down() {
  _dash_stop_group "${DASH_PID:-}"
  if [ -n "${T:-}" ]; then rm -rf "$T"; fi
  DASH_PID=""; T=""; trap - EXIT
}
_ds_post() { # <check|save> <json> [extra curl args...] -> the status; the answer is in $T/body
  local verb="$1" b="$2"; shift 2
  curl -s -m 30 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' "$@" \
    -d "$b" "http://127.0.0.1:$DASH_PORT/api/v2/settings/$verb"
}

test_the_feed_is_cels_list_and_carries_no_secret_value() {
  _ds_boot
  local feed; feed="$(curl -s -m 30 "http://127.0.0.1:$DASH_PORT/api/v2/settings")"
  assert_eq "$(jq -r '.error' <<<"$feed")" "null" || return 1
  assert_eq "$(jq -r '[.keys[] | select(.key == "box.min_available_mb")] | "\(.[0].value) \(.[0].from) \(.[0].how)"' <<<"$feed")" "4000 box cel" || return 1
  assert_eq "$(jq -c '.workspaces' <<<"$feed")" '[{"name":"alpha","products":["widget"],"repos":[],"product_repos":{"widget":["widget"]}}]' || return 1
  # every key cel lists is on the screen's feed
  assert_eq "$(jq -r '[.keys[].key] | length > 70' <<<"$feed")" true || return 1
  case "$feed" in *PLANTED*) echo "a planted secret reached the browser"; return 1;; esac
  assert_eq "$(jq -r '.keys[] | select(.key == "classifier.key") | .set' <<<"$feed")" true || return 1
  _ds_down
}

test_check_and_save_run_cels_setter_and_pass_its_words_through() {
  _ds_boot
  local before; before="$(cat "$T/config.yaml")"
  assert_eq "$(_ds_post check '{"key":"box.min_available_mb","value":"4500"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_eq "$(jq -r .checked "$T/body")" true || return 1
  assert_eq "$(cat "$T/config.yaml")" "$before" || { echo "check wrote"; return 1; }
  # an invalid value: cel's words, nothing written
  assert_eq "$(_ds_post save '{"key":"box.max_swap_pct","value":"101"}' -H "x-cel-csrf: $TOKEN")" 409 || return 1
  assert_contains "$(jq -r .message "$T/body")" "box.max_swap_pct must be from 1 to 100 %" || return 1
  assert_eq "$(cat "$T/config.yaml")" "$before" || { echo "a refused save wrote"; return 1; }
  # a key with no setter
  assert_eq "$(_ds_post save '{"key":"policy.merge","value":"people"}' -H "x-cel-csrf: $TOKEN")" 409 || return 1
  assert_contains "$(jq -r .message "$T/body")" "edit it by hand in workspace.yaml" || return 1
  # a valid one is written, and the feed shows it
  assert_eq "$(_ds_post save '{"key":"box.min_available_mb","value":"4500"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/config.yaml")" "min_available_mb: 4500" || return 1
  assert_eq "$(curl -s "http://127.0.0.1:$DASH_PORT/api/v2/settings" | jq -r '.keys[] | select(.key == "box.min_available_mb") | .value')" 4500 || return 1
  # a bad shape is refused before cel runs
  assert_eq "$(_ds_post save '{"key":"a;b","value":"1"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_ds_post save '{"key":"box.max_swap_pct","value":"-1"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  _ds_down
}

test_a_save_needs_the_control_token() {
  _ds_boot
  local before; before="$(cat "$T/config.yaml")"
  assert_eq "$(_ds_post save '{"key":"box.min_available_mb","value":"4500"}')" 403 || return 1
  assert_eq "$(_ds_post save '{"key":"box.min_available_mb","value":"4500"}' -H 'x-cel-csrf: wrong-token-wrong-token-wrong-token')" 403 || return 1
  assert_eq "$(_ds_post save '{"key":"box.min_available_mb","value":"4500"}' -H "x-cel-csrf: $TOKEN" -H 'Host: evil.example')" 403 || return 1
  assert_eq "$(cat "$T/config.yaml")" "$before" || return 1
  _ds_down
}

test_a_dashboard_an_agent_started_refuses_a_save_but_checks() {
  _ds_boot CEL_ROLE=solo
  local before; before="$(cat "$T/config.yaml")"
  assert_eq "$(_ds_post save '{"key":"box.min_available_mb","value":"4500"}' -H "x-cel-csrf: $TOKEN")" 403 || return 1
  assert_contains "$(jq -r .message "$T/body")" "the owner's" || return 1
  assert_eq "$(cat "$T/config.yaml")" "$before" || return 1
  # a check writes nothing, so an agent's dashboard still answers it: cel's own verdict, not a refusal
  assert_eq "$(_ds_post check '{"key":"box.min_available_mb","value":"4500"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_eq "$(jq -r '[.ok, .checked] | @csv' "$T/body")" "true,true" || return 1
  assert_eq "$(_ds_post check '{"key":"box.min_available_mb","value":"12"}' -H "x-cel-csrf: $TOKEN")" 409 || return 1
  assert_eq "$(cat "$T/config.yaml")" "$before" || return 1
  _ds_down
}

# A stand-in cel that logs each call, so the server's own reads and writes can be counted.
_ds_boot_stub() { # <list answer exit code> [list delay seconds]
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/home" "$T/state"
  cat >"$T/bin/cel" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_STATE/calls.log"
[ "$1" = settings ] || { printf '[]'; exit 0; }
case "$2" in
  list) sleep "${STUB_DELAY:-0}"; [ "${STUB_FAIL:-0}" = 0 ] || { echo "cel settings list: boom" >&2; exit 1; }
        printf '%s' '{"keys":[],"workspaces":[],"unused":[],"box_config":"/x/config.yaml"}' ;;
  set) printf '%s' '{"ok":true,"key":"k","value":"1","checked":false,"message":"saved"}' ;;
esac
STUB
  chmod +x "$T/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"; printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  export STUB_STATE="$T/state" STUB_FAIL="${1:-0}" STUB_DELAY="${2:-0}" HOME="$T/home" CEL_REGISTRY="$T/registry.yaml"
  trap '_ds_down' EXIT
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
_ds_lists() { grep -c '^settings list' "$T/state/calls.log" 2>/dev/null || true; }

test_concurrent_asks_share_one_cel_settings_list() {
  _ds_boot_stub 0 1
  local i pids=()
  for i in 1 2 3 4 5 6; do curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/settings" & pids+=($!); done
  wait "${pids[@]}"
  assert_eq "$(_ds_lists)" 1 || { cat "$T/state/calls.log"; return 1; }
  _ds_down
}

test_a_failed_list_is_kept_briefly_and_said_in_cels_words() {
  _ds_boot_stub 1 0
  local a b
  a="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/settings")"; b="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/settings")"
  assert_eq "$(jq -r .error <<<"$a")" "cel settings list: boom" || return 1
  assert_eq "$a" "$b" || return 1
  assert_eq "$(_ds_lists)" 1 || { echo "a failing cel was asked again at once"; return 1; }
  _ds_down
}

test_the_other_drafts_are_passed_to_cel_as_assumptions_and_a_bad_one_never_reaches_it() {
  _ds_boot_stub 0 0
  assert_eq "$(_ds_post save '{"key":"box.min_available_mb","value":"7000","assume":{"box.warn_available_mb":8000}}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/state/calls.log")" "settings set box.min_available_mb 7000 --assume box.warn_available_mb=8000 --json" || return 1
  : >"$T/state/calls.log"
  assert_eq "$(_ds_post save '{"key":"box.min_available_mb","value":"7000","assume":{"box.warn_available_mb":"a b"}}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_ds_post save '{"key":"box.min_available_mb","value":"7000","assume":[1]}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(grep -c '^settings set' "$T/state/calls.log" || true)" 0 || return 1
  _ds_down
}
