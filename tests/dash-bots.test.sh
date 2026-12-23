# shellcheck shell=bash
# The Bots page's routes through the real dashboard server (tools/dash/v2.mjs): GET /api/v2/bots (the
# declared bots as `cel bot list --json` gives them, with each bot's state, last run, spend today and
# latest report, read from its own folder), GET /api/v2/bots/detail (its recent runs and report texts),
# and the owner's POST /api/v2/bots/enable|disable|run, each one cel's own verb. A read writes nothing;
# a write needs the dashboard's control token and an owner's dashboard. cel is a stub that logs its
# argv, and the bot folders are under a temp dir, so no box bot is read or written.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"

_dbt_boot() { # [env assignments for the server...]
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha" "$T/home" "$T/state" "$T/bots" "$T/state/bots"
  local today; today="$(date +%F)" # the bots' days are the box's own (tools/bots/store.mjs dayOf)
  local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  cat >"$T/bin/cel" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_STATE/calls.log"
[ "$1" = bot ] || { printf '[]'; exit 0; }
case "$2" in
  list)
    [ -n "${STUB_UNKNOWN_WS:-}" ] && { printf '%s' '[{"file":"housekeeper.yaml","id":"housekeeper","enabled":true,"about":"Reads every repo","scope":{"kind":"box","workspace":"gamma"},"run":{"mode":"heartbeat","every_minutes":60},"may":"read","outside":[],"cap":{"per_run_usd":0.05,"per_day_usd":0.5},"valid":true,"workspace_known":false}]'; exit 0; }
    printf '%s' '[{"file":"housekeeper.yaml","id":"housekeeper","enabled":true,"about":"Reads every repo","scope":{"kind":"box","workspace":"alpha"},"run":{"mode":"heartbeat","every_minutes":60},"may":"read","outside":[],"cap":{"per_run_usd":0.05,"per_day_usd":0.5},"valid":true},{"file":"docs.yaml","id":"docs","enabled":false,"about":"Docs for merged PRs","scope":{"kind":"product","workspace":"alpha","product":"widget"},"run":{"mode":"triggered","on":["pr_merged"]},"may":"pr","outside":["forge:open-pr"],"cap":{"per_run_usd":0.1,"per_day_usd":1},"valid":true},{"file":"broken.yaml","id":null,"valid":false}'
    [ -e "$STUB_STATE/added-security" ] && printf '%s' ',{"file":"security.yaml","id":"security","enabled":false,"about":"Reads each repo for leaked secrets","scope":{"kind":"box","workspace":"alpha"},"run":{"mode":"scheduled","cron":"0 3 * * *"},"may":"read","outside":[],"cap":{"per_run_usd":0.5,"per_day_usd":1},"valid":true}'
    printf '%s' ']' ;;
  templates)
    [ -n "${STUB_TEMPLATES_FAIL:-}" ] && { echo "the templates folder is unreadable" >&2; exit 1; }
    printf '%s' '[{"file":"/box/templates/housekeeper.yaml","id":"housekeeper","about":"Hourly look at every repo","enabled":false,"scope":{"kind":"box","workspace":"my-workspace"},"run":{"mode":"heartbeat","every_minutes":60},"may":"read","outside":[],"cap":{"per_run_usd":0.05,"per_day_usd":0.5},"valid":true},{"file":"/box/templates/docs.yaml","id":"docs","about":"Reads each repo docs against its code","enabled":false,"scope":{"kind":"box","workspace":"my-workspace"},"run":{"mode":"scheduled","cron":"0 6 * * 1"},"may":"read","outside":[],"cap":{"per_run_usd":0.5,"per_day_usd":1},"valid":true},{"file":"/box/templates/security.yaml","id":"security","about":"Reads each repo for leaked secrets","enabled":false,"scope":{"kind":"box","workspace":"my-workspace"},"run":{"mode":"scheduled","cron":"0 3 * * *"},"may":"read","outside":[],"cap":{"per_run_usd":0.5,"per_day_usd":1},"valid":true},{"file":"/box/templates/research.yaml","id":"research","about":"Looks for news, releases and advisories","enabled":false,"scope":{"kind":"box","workspace":"my-workspace"},"run":{"mode":"scheduled","cron":"0 7 * * 1"},"may":"read","outside":[],"cap":{"per_run_usd":0.5,"per_day_usd":1},"valid":true},{"file":"/box/templates/broken.yaml","id":null,"valid":false}]' ;;
  add)
    case "$3" in
      housekeeper|docs) echo "cel bot: not added: $3 already exists" >&2; exit 1 ;;
      *) : > "$STUB_STATE/added-$3"; printf '%s\n' "added $3 (off): $STUB_STATE/bots/$3.yaml" "turn it on with: cel bot enable $3" ;;
    esac ;;
  enable) printf '%s\n' "$3 is on: it runs by its own schedule, within its caps" ;;
  disable) printf '%s\n' "$3 is off and stopped: nothing of it runs, a round in progress ends" ;;
  run)
    case "$3" in
      docs) printf '%s\n' "docs: stopped - the owner stopped this bot"; exit 1 ;;
      *) printf '%s\n' "$3: reported - one finding"; exit 0 ;;
    esac ;;
  set-workspace)
    case "$4" in
      gamma) echo "cel bot: no workspace 'gamma' is registered here (registered: alpha, beta): nothing changed" >&2; exit 1 ;;
      *) printf '%s\n' "$3 now belongs to workspace $4 (it stays off)" ;;
    esac ;;
  *) exit 2 ;;
esac
STUB
  chmod +x "$T/bin/cel"
  # the housekeeper: one heartbeat run today, and one report
  mkdir -p "$T/state/bots/housekeeper/reports"
  printf '{"stopped":false,"days":{"%s":{"spent":0.12}},"fingerprint":"abc","runs":[{"at":"%s","ended":"%s","trigger":"heartbeat","outcome":"reported","spent":0.12,"said":"one finding","findings":1}]}' \
    "$today" "$now" "$now" > "$T/state/bots/housekeeper/state.json"
  printf 'PRs with no change for two days: widget#4\n' > "$T/state/bots/housekeeper/reports/2026-12-21T09-00-00-000Z.md"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  export STUB_STATE="$T/state" HOME="$T/home" CEL_REGISTRY="$T/registry.yaml"
  export CEL_BOTS_STATE_DIR="$T/state/bots" CEL_BOTS_DIR="$T/bots"
  [ $# -eq 0 ] || export "$@"
  trap '_dbt_down' EXIT
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
_dbt_down() {
  _dash_stop_group "${DASH_PID:-}"
  if [ -n "${T:-}" ]; then rm -rf "$T"; fi
  DASH_PID=""; T=""; trap - EXIT
}
_dbt_post() { # <verb> <json> [extra curl args...]
  local verb="$1" b="$2"; shift 2
  curl -s -m 60 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' "$@" \
    -d "$b" "http://127.0.0.1:$DASH_PORT/api/v2/bots/$verb"
}

test_the_feed_is_the_declared_bots_with_state_last_run_spend_and_latest_report() {
  _dbt_boot
  local feed; feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/bots")"
  assert_eq "$(jq -c '[.error, (.bots | length)]' <<<"$feed")" '[null,3]' || return 1
  local hk; hk="$(jq -c '.bots[] | select(.id == "housekeeper")' <<<"$feed")"
  assert_eq "$(jq -c '[.state, .scope.kind, .may, .cap.per_day_usd, .spent_today, .last_run.outcome, .last_run.spent, .reports_count]' <<<"$hk")" \
    '["on","box","read",0.5,0.12,"reported",0.12,1]' || return 1
  assert_contains "$(jq -r .latest_report.head <<<"$hk")" "PRs with no change" || return 1
  assert_eq "$(jq -r '.latest_report.at' <<<"$hk")" "2026-12-21T09:00:00.000Z" || return 1
  assert_eq "$(jq -r '.next.at != null' <<<"$hk")" true || return 1
  local docs; docs="$(jq -c '.bots[] | select(.id == "docs")' <<<"$feed")"
  assert_eq "$(jq -c '[.state, .scope.product, .outside, .next.at, .last_run, .latest_report]' <<<"$docs")" \
    '["off","widget",["forge:open-pr"],null,null,null]' || return 1
  assert_eq "$(jq -c '.bots[] | select(.id == null) | [.valid, .state]' <<<"$feed")" '[false,"invalid"]' || return 1
  _dbt_down
}

test_reading_the_page_calls_cels_list_and_writes_nothing() {
  _dbt_boot
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/bots"
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/bots/detail?id=housekeeper"
  # calls.log is the stub cel's record of what it was asked, not the page's: a read that finds its
  # cached list stale under load asks cel again and appends to it, which is a read, not a write
  local before after
  before="$(find "$T/state" "$T/bots" -type f ! -name calls.log -exec cksum {} + | sort)"
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/bots"
  after="$(find "$T/state" "$T/bots" -type f ! -name calls.log -exec cksum {} + | sort)"
  assert_eq "$before" "$after" || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot list --json" || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot templates --json" || return 1
  if grep -q '^bot \(enable\|disable\|run\|add\)' "$T/state/calls.log"; then echo "a read ran a bot verb"; _dbt_down; return 1; fi
  _dbt_down
}

test_detail_gives_recent_runs_and_report_text_and_refuses_a_bad_name() {
  _dbt_boot
  local d; d="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/bots/detail?id=housekeeper")"
  assert_eq "$(jq -c '[.runs[0].outcome, .runs[0].trigger, (.reports | length), .reports[0].name]' <<<"$d")" \
    '["reported","heartbeat",1,"2026-12-21T09-00-00-000Z.md"]' || return 1
  assert_contains "$(jq -r '.reports[0].text' <<<"$d")" "widget#4" || return 1
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/bots/detail?id=../etc")" 400 || return 1
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/bots/detail?id=nope")" 404 || return 1
  _dbt_down
}

test_enable_disable_and_run_now_are_cels_verbs() {
  _dbt_boot
  assert_eq "$(_dbt_post enable '{"id":"docs"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/body")" "docs is on" || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot enable docs" || return 1
  assert_eq "$(_dbt_post disable '{"id":"docs"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot disable docs" || return 1
  assert_eq "$(_dbt_post run '{"id":"housekeeper"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/body")" "housekeeper: reported" || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot run housekeeper" || return 1
  _dbt_down
}

test_a_run_cel_refuses_comes_back_as_cels_words() {
  _dbt_boot
  # the owner's stop: cel exits 1 with its outcome line
  assert_eq "$(_dbt_post run '{"id":"docs"}' -H "x-cel-csrf: $TOKEN")" 409 || return 1
  assert_contains "$(cat "$T/body")" "the owner stopped this bot" || return 1
  _dbt_down
}

test_a_write_needs_the_token_and_an_agents_dashboard_refuses_it() {
  _dbt_boot
  assert_eq "$(_dbt_post enable '{"id":"docs"}')" 403 || return 1
  assert_eq "$(_dbt_post run '{"id":"housekeeper"}' -H 'x-cel-csrf: wrong-token-wrong-token-wrong-token')" 403 || return 1
  assert_eq "$(grep -c '^bot \(enable\|disable\|run\)' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
  _dbt_boot CEL_ROLE=solo
  assert_eq "$(_dbt_post enable '{"id":"docs"}' -H "x-cel-csrf: $TOKEN")" 403 || return 1
  assert_contains "$(cat "$T/body")" "the owner's" || return 1
  assert_eq "$(_dbt_post run '{"id":"housekeeper"}' -H "x-cel-csrf: $TOKEN")" 403 || return 1
  assert_eq "$(grep -c '^bot \(enable\|disable\|run\)' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
}

test_a_bad_or_undeclared_id_never_reaches_cel() {
  _dbt_boot
  assert_eq "$(_dbt_post enable '{"id":"../docs"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_dbt_post enable '{"id":"Docs"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_dbt_post run '{"id":"nope"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_dbt_post run '{}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(grep -c '^bot \(enable\|disable\|run\)' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
}

# The templates that ship and are not yet declared are the feed's `templates`: a template whose id a bot declares is
# not listed (the bot is), and a template that is not valid says so with no Add.
test_the_feed_carries_the_shipped_templates_not_yet_added() {
  _dbt_boot
  local feed; feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/bots")"
  assert_eq "$(jq -c '[.error, .unavailable, [.templates[].id]]' <<<"$feed")" '[null,null,["security","research",null]]' || return 1
  assert_eq "$(jq -c '.templates[] | select(.id == "security") | [.valid, .about, .scope.kind, .run.mode, .may, .outside, .cap.per_day_usd]' <<<"$feed")" \
    '[true,"Reads each repo for leaked secrets","box","scheduled","read",[],1]' || return 1
  local bad; bad="$(jq -c '.templates[] | select(.id == null)' <<<"$feed")"
  assert_eq "$(jq -c '[.valid, .scope]' <<<"$bad")" '[false,null]' || return 1
  assert_contains "$(jq -r .error <<<"$bad")" "not valid" || return 1
  _dbt_down
}

# A failing templates read is said in `unavailable`, never an empty list: the bots still list, and Add is refused as nothing changed.
test_a_failed_templates_read_is_said_in_unavailable_and_add_changes_nothing() {
  _dbt_boot STUB_TEMPLATES_FAIL=1
  local feed; feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/bots")"
  assert_eq "$(jq -c '[.error, (.bots | length), .templates, .unavailable]' <<<"$feed")" '[null,3,[],"cel bot templates did not answer"]' || return 1
  assert_eq "$(_dbt_post add '{"id":"security","workspace":"alpha"}' -H "x-cel-csrf: $TOKEN")" 502 || return 1
  assert_contains "$(cat "$T/body")" "nothing changed" || return 1
  assert_eq "$(grep -c '^bot add' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
}

# The owner's Add: cel's own `bot add <id>`, for the owner, the template's id checked against the shipped list. The feed is read
# again after it, so the template is a declared bot (off), and its switch is cel's enable as for any declared bot.
test_add_runs_cels_add_for_the_owner_and_the_feed_is_read_again() {
  _dbt_boot
  assert_eq "$(_dbt_post add '{"id":"security","workspace":"alpha"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/body")" "turn it on with: cel bot enable security" || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot add security --workspace alpha" || return 1
  local feed; feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/bots")"
  assert_eq "$(jq -c '.bots[] | select(.id == "security") | [.enabled, .state, .may, .scope.kind]' <<<"$feed")" '[false,"off","read","box"]' || return 1
  assert_eq "$(jq -c '[.templates[].id]' <<<"$feed")" '["research",null]' || return 1
  assert_eq "$(_dbt_post enable '{"id":"security"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot enable security" || return 1
  _dbt_down
}

# Add names the workspace the bot belongs to: a template's own is a placeholder, so without one, or with a bad one, nothing runs.
test_add_without_a_workspace_or_with_a_bad_one_never_reaches_cel() {
  _dbt_boot
  assert_eq "$(_dbt_post add '{"id":"security"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_dbt_post add '{"id":"security","workspace":"bad name"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(grep -c '^bot add' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
}

# cel's own refusal comes back in its words: a template already declared is not added twice.
test_add_of_a_template_already_declared_is_cels_refusal_in_its_words() {
  _dbt_boot
  assert_eq "$(_dbt_post add '{"id":"docs","workspace":"alpha"}' -H "x-cel-csrf: $TOKEN")" 409 || return 1
  assert_contains "$(cat "$T/body")" "docs already exists" || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot add docs" || return 1
  _dbt_down
}

# Add is the owner's write: no dashboard token, or an agent's dashboard, and nothing runs.
test_add_is_refused_without_the_token_and_on_an_agents_dashboard() {
  _dbt_boot
  assert_eq "$(_dbt_post add '{"id":"security","workspace":"alpha"}')" 403 || return 1
  assert_eq "$(grep -c '^bot add' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
  _dbt_boot CEL_ROLE=solo
  assert_eq "$(_dbt_post add '{"id":"security","workspace":"alpha"}' -H "x-cel-csrf: $TOKEN")" 403 || return 1
  assert_contains "$(cat "$T/body")" "the owner's" || return 1
  assert_eq "$(grep -c '^bot add' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
}

# A name that is not a shipped template never reaches cel: not a bot's, not a path, not a broken template's.
test_a_name_that_is_not_a_shipped_template_never_reaches_cel() {
  _dbt_boot
  local id
  for id in nope widget broken '../security' ''; do
    assert_eq "$(_dbt_post add "{\"id\":\"$id\"}" -H "x-cel-csrf: $TOKEN")" 400 || { echo "id '$id'"; return 1; }
  done
  assert_eq "$(_dbt_post add '{}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(grep -c '^bot add' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
}

# The owner's set-workspace of one declared bot (the Bots page's row): cel's own verb, the owner's alone, and a workspace the registry does
# not name is cel's refusal in its words. The feed says so on a bot whose workspace cel does not know.
test_the_feed_says_a_bot_whose_workspace_cel_does_not_know_it() {
  _dbt_boot STUB_UNKNOWN_WS=1
  local feed; feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/bots")"
  assert_eq "$(jq -c '.bots[0] | [.id, .scope.workspace, .workspace_known]' <<<"$feed")" '["housekeeper","gamma",false]' || return 1
  _dbt_down
}

test_set_workspace_is_cels_verb_and_refused_to_an_agents_dashboard() {
  _dbt_boot
  assert_eq "$(_dbt_post set-workspace '{"id":"housekeeper","workspace":"beta"}' -H "x-cel-csrf: $TOKEN")" 200 || return 1
  assert_contains "$(cat "$T/body")" "housekeeper now belongs to workspace beta" || return 1
  assert_contains "$(cat "$T/state/calls.log")" "bot set-workspace housekeeper beta" || return 1
  assert_eq "$(_dbt_post set-workspace '{"id":"housekeeper","workspace":"beta"}')" 403 || return 1
  _dbt_down
  _dbt_boot CEL_ROLE=solo
  assert_eq "$(_dbt_post set-workspace '{"id":"housekeeper","workspace":"beta"}' -H "x-cel-csrf: $TOKEN")" 403 || return 1
  assert_contains "$(cat "$T/body")" "the owner's" || return 1
  assert_eq "$(grep -c '^bot set-workspace' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
}

test_set_workspace_refuses_a_name_cel_does_not_register_and_a_bad_request_before_cel() {
  _dbt_boot
  assert_eq "$(_dbt_post set-workspace '{"id":"housekeeper","workspace":"gamma"}' -H "x-cel-csrf: $TOKEN")" 409 || return 1
  assert_contains "$(cat "$T/body")" "no workspace 'gamma' is registered here" || return 1
  assert_eq "$(_dbt_post set-workspace '{"id":"housekeeper"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_dbt_post set-workspace '{"id":"housekeeper","workspace":"bad name"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(_dbt_post set-workspace '{"id":"nope","workspace":"beta"}' -H "x-cel-csrf: $TOKEN")" 400 || return 1
  assert_eq "$(grep -c '^bot set-workspace nope\|bad name' "$T/state/calls.log" 2>/dev/null || true)" 0 || return 1
  _dbt_down
}
