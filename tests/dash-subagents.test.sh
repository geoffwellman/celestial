# shellcheck shell=bash
# The Subagent models screen's routes (/api/v2/subagents and the POST
# /api/v2/subagents/check and /save): each runs `cel subagents ... --json`, passes
# cel's answer through, refuses a bad shape before cel runs, needs the dashboard's
# control token, and a dashboard an agent started refuses a save. cel is a stub
# that logs its argv, so no box config is read or written.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"

_dsa_boot() { # [env assignments for the server...]
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/home" "$T/state"
  cat >"$T/bin/cel" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_STATE/calls.log"
[ "$1" = subagents ] || { printf '[]'; exit 0; }
case "$2" in
  list) printf '%s' '{"classes":[{"id":"scout","label":"Scouting and search","help":"Searching","omp_role":"smol"}],"default":{"scout":"claude-haiku-5-5"},"workspaces":[{"name":"alpha","pool":"work","models":{"scout":"claude-haiku-5-5"},"overrides":{}}]}' ;;
  spend) printf '%s' '{"attributable":false,"classes":[],"message":"Spend per class cannot be shown."}' ;;
  unset) printf '%s' '{"ok":true,"class":"scout","model":null,"message":"removed"}' ;;
  set)
    case "$3 $4" in
      "scout claude-nope-9") printf '%s' '{"ok":false,"message":"cel subagents set: class scout: claude-nope-9 is refused for workspace alpha: the gateway does not serve it; nothing written"}'; exit 1 ;;
      *) printf '%s' '{"ok":true,"class":"scout","model":"claude-haiku-5-5","message":"saved"}' ;;
    esac ;;
esac
STUB
  chmod +x "$T/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  export STUB_STATE="$T/state" HOME="$T/home" CEL_REGISTRY="$T/registry.yaml"
  [ $# -eq 0 ] || export "$@"
  trap '_dsa_down' EXIT
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
_dsa_down() {
  _dash_stop_group "${DASH_PID:-}"
  if [ -n "${T:-}" ]; then rm -rf "$T"; fi
  DASH_PID=""; T=""; trap - EXIT
}
_dsa_post() { # <check|save> <json> [extra curl args...]
  local verb="$1" b="$2"; shift 2
  curl -s -m 20 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' "$@" \
    -d "$b" "http://127.0.0.1:$DASH_PORT/api/v2/subagents/$verb"
}

test_the_feed_is_cels_list_and_says_plainly_what_spend_cannot_be_told() {
  _dsa_boot
  local feed; feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/subagents")"
  assert_eq "$(jq -c '[.error, .classes[0].id, .default.scout, .workspaces[0].name, .workspaces[0].pool, .spend.attributable]' <<<"$feed")" '[null,"scout","claude-haiku-5-5","alpha","work",false]' || return 1
  assert_contains "$(jq -r .spend.message <<<"$feed")" "cannot be shown" || return 1
  assert_contains "$(cat "$T/state/calls.log")" "subagents list --json" || return 1
  _dsa_down
}

test_check_and_save_run_cels_verb_and_pass_its_words_through() {
  _dsa_boot
  assert_eq "$(_dsa_post check '{"class":"scout","model":"claude-haiku-5-5","ws":"alpha"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/state/calls.log")" "subagents set scout claude-haiku-5-5 --ws alpha --json --check" || return 1
  assert_eq "$(_dsa_post save '{"class":"scout","model":"claude-haiku-5-5"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/state/calls.log")" "subagents set scout claude-haiku-5-5 --json" || return 1
  # an empty model takes the class's model back out
  assert_eq "$(_dsa_post save '{"class":"scout","model":"","ws":"alpha"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/state/calls.log")" "subagents unset scout --ws alpha --json" || return 1
  assert_eq "$(_dsa_post check '{"class":"scout","model":null}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/state/calls.log")" "subagents unset scout --json --check" || return 1
  # a refusal is cel's words
  assert_eq "$(_dsa_post save '{"class":"scout","model":"claude-nope-9"}' -H "x-cel-csrf: $TOKEN")" 409 || return 1
  assert_contains "$(jq -r .message "$T/body")" "class scout: claude-nope-9 is refused for workspace alpha" || return 1
  # a bad shape never reaches cel
  : >"$T/state/calls.log"
  assert_eq "$(_dsa_post save '{"class":"scout","model":"gpt-5"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_dsa_post save '{"class":"a b","model":"claude-x"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_dsa_post save '{"class":"scout","model":"claude-x","ws":"../x"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(grep -c '^subagents' "$T/state/calls.log" || true)" 0 || return 1
  _dsa_down
}

test_a_save_needs_the_token_and_an_agents_dashboard_refuses_it() {
  _dsa_boot
  assert_eq "$(_dsa_post save '{"class":"scout","model":"claude-haiku-5-5"}')" 403 || return 1
  assert_eq "$(_dsa_post save '{"class":"scout","model":"claude-haiku-5-5"}' -H 'x-cel-csrf: wrong-token-wrong-token-wrong-token')" 403 || return 1
  assert_eq "$(grep -c 'subagents set' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dsa_down
  _dsa_boot CEL_ROLE=solo
  assert_eq "$(_dsa_post save '{"class":"scout","model":"claude-haiku-5-5"}' -H "x-cel-csrf: $TOKEN")" 403 || return 1
  assert_contains "$(jq -r .message "$T/body")" "the owner's" || return 1
  assert_eq "$(grep -c 'subagents set' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dsa_down
}
