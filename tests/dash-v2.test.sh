# shellcheck shell=bash
# The dashboard v2 data feeds (/api/v2/*) and its one control door
# (/api/v2/act). Every feed is read against a fixture inbox, sample
# ring and a stub gh that logs its argv - so "one gh pass serves three cards"
# is a line count, not a hope.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/ports.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)

_v2_ago() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }

_v2_boot() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha/.cel" "$T/bundle" "$T/inbox" "$T/home" "$T/state"
  printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[{\"agent\":\"pi\",\"agent_status\":\"idle\",\"cwd\":\"$T/wt/widget-ok\",\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\"}],\"workspaces\":[],\"panes\":[]}}'" > "$T/bin/herdr"
  local m1 m2 c1 c2
  m1="$(_v2_ago 7200)"; c1="$(_v2_ago 43200)"; m2="$(_v2_ago 90000)"; c2="$(_v2_ago 100000)"
  cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/gh.log"
case "\$*" in
  *--state\ merged*) printf '[{"number":7,"title":"add widget","url":"https://example.invalid/pr/7","headRefName":"ABC-1-widget","createdAt":"$c1","mergedAt":"$m1"},{"number":6,"title":"gadget fix","url":"https://example.invalid/pr/6","headRefName":"ABC-2-gadget","createdAt":"$c2","mergedAt":"$m2"}]' ;;
  *--state\ open*) printf '[{"number":9,"title":"clash","url":"https://example.invalid/pr/9","headRefName":"ABC-3-clash","mergeable":"CONFLICTING","reviewDecision":"","updatedAt":"$m1","statusCheckRollup":[{"name":"suite","status":"COMPLETED","conclusion":"FAILURE"}]},{"number":10,"title":"redo","url":"https://example.invalid/pr/10","headRefName":"ABC-4-redo","mergeable":"MERGEABLE","reviewDecision":"CHANGES_REQUESTED","updatedAt":"$m1","statusCheckRollup":[{"name":"suite","status":"COMPLETED","conclusion":"SUCCESS"}]}]' ;;
  *) printf '[]' ;;
esac
EOF
  # cel itself, except quota, which would read the live accounts
  cat >"$T/bin/cel" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/cel.log"
# a launch, a restart or a stop is only recorded, argument by argument: a test never starts or stops a pane
case "\$1 \$2" in "agent start"|"agent restart"|"agent stop") printf '%q ' "\$@" >> "$T/run.log"; printf '\n' >> "$T/run.log"; [ -x "$T/on-run" ] && "$T/on-run"; exit 0;; esac
if [ "\$1" = serve ]; then
  case "\$2 \$3" in
    "stop shop-server") exit 0;;
    "preview --list") printf '[{"name":"widget-preview","repo":"widget","pr":42,"urls":["http://dev:5173"]}]'; exit 0;;
    "preview widget#42") [ "\$4" = --stop ]; exit \$?;;
    "list --json") printf '[{}, {"name":" "},{"name":"widget-preview","last_request_at":1700000000,"owner":"alpha-orch","workspace":"alpha","port":5173,"memory_mb":81,"age_seconds":120,"managed":true,"permanent":false},{"name":"shop-server","owner":"shop-orch","workspace":"alpha","port":8090,"memory_mb":117,"age_seconds":99999,"managed":true,"permanent":true,"working_directory":"/srv/shop","command":"/opt/shop/run"}]'; exit 0;;
    "adopt --json") printf '[{"unit":"vite-old","pid":21,"memory_mb":240,"age_seconds":4000,"worktree":"/tmp/demo","managed":false}]'; exit 0;;
  esac
fi
if [ "\$1" = services ]; then
  if [ "\$3" = bundle ]; then printf '[{"name":"gadget-preview","workspace":"bundle","port":8101,"state":"down"}]'
  else printf '[]'; fi
  exit 0
fi
if [ "\$1" = quota ] && [ -f "$T/quota.json" ]; then cat "$T/quota.json"; exit 0; fi
if [ "\$1" = quota ]; then printf '%s' '{"subscriptions":[{"provider":"claude","label":"alpha@example.invalid","windows":[{"name":"5h","scope":null,"used_pct":40,"resets_at":"$(date -u -d '@'$(( $(date +%s) + 9000 )) +%Y-%m-%dT%H:%M:%SZ)"}]}]}'; exit 0; fi
if [ "\$1" = fleet ]; then printf '%s' '{"workspaces":[{"name":"alpha","units":[{"name":"widget","mode":"solo","repos":["widget"],"solo_worktrees":3}],"orchestrators":[{"name":"widget-orch","ws":"alpha","product":"widget","model":"gw/claude-opus","since":1795000000,"unread":2}]}],"box":{"total_mb":8192,"used_pct":40,"agents_rss_mb":1024}}'; exit 0; fi
if [ "\$1 \$2" = "pr approvals" ] && [ -x "$T/approvals" ]; then "$T/approvals" "\$@"; exit \$?; fi
if [ "\$1 \$2" = "gateway pools" ] && [ -x "$T/pools" ]; then "$T/pools" "\$@"; exit \$?; fi
if [ "\$1" = backlog ] && [ -x "$T/backlog" ]; then "$T/backlog" "\$@"; exit \$?; fi
if [ "\$1 \$2 \$3" = "pipeline run list" ] && [ -x "$T/runlist" ]; then "$T/runlist" "\$@"; exit \$?; fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$T/bin/herdr" "$T/bin/gh" "$T/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  bundle: {path: "%s/bundle"}\n' "$T" "$T" > "$T/registry.yaml"
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n' > "$T/alpha/workspace.yaml"
  printf 'name: bundle\n' > "$T/bundle/workspace.yaml"
  cat >"$T/inbox/alpha.jsonl" <<EOF
{"id":"1000000000000000001","ts":"$(_v2_ago 3000)","to":"alpha-orch","from":"steward","kind":"decision","message":"pick a style"}
{"id":"1000000000000000002","ts":"$(_v2_ago 2000)","to":"root","from":"steward","kind":"resolution","ref":"1000000000000000001","message":"resolved"}
{"id":"1000000000000000003","ts":"$(_v2_ago 1000)","to":"root","from":"steward","kind":"blocked","message":"provider down"}
{"id":"1000000000000000004","ts":"$(_v2_ago 500)","to":"widget-orch","from":"alpha-orch","kind":"status","message":"rebase please"}
EOF
  # the steward's ring: two load samples and a pane's status
  {
    printf '{"ts":"%s","load":1.5,"mem_pct":40,"swap_pct":2,"panes":[{"cwd":"%s/wt/widget-ok","status":"working"}]}\n' "$(_v2_ago 7000)" "$T"
    printf '{"ts":"%s","load":2.5,"mem_pct":50,"swap_pct":3,"panes":[{"cwd":"%s/wt/widget-ok","status":"idle"}]}\n' "$(_v2_ago 600)" "$T"
  } > "$T/state/samples.jsonl"
  # CEL_REX_STATE: this fixture's own managed-Rex receipts (none until a test
  # adds one), so the roster - `cel agent list --json` - is the stub herdr's
  # plus exactly what the test records
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_REVIEW_DIR="$T/reviews" CEL_REX_STATE="$T/rex"
  if [ -n "${_V2_FAIL_GH:-}" ]; then cp "$T/bin/gh" "$T/bin/gh.ok"; printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"; fi
  export CEL_AFK_STATE="$T/afk"
  export CEL_DASH_ACTIVITY_KEEP=5
  export CEL_SAMPLES_FILE="$T/state/samples.jsonl" CEL_DASH_STATE_DIR="$T/state" CEL_DASH_CEL="$T/bin/cel"
  if [ "${_V2_HOME_WORLD:-}" = 1 ]; then _v2_home_world || return 1; fi
  trap '_v2_down' EXIT
  _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\",\"slug\":\"alpha/widget\"}],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}
# the healed ask must see gh's answer, not the degraded one served while a
# slow retry runs: give the retry all the time it needs, and hold a failed
# repo read back for no time (test_v2_a_failed_repo_read_is_negative_cached
# covers the hold)
_v2_boot_failing_gh() { _V2_FAIL_GH=1 CEL_DASH_DEGRADED_WAIT_MS=20000 CEL_DASH_DEGRADED_RETRY_MS=1 CEL_DASH_REPO_RETRY_MS=1 _v2_boot; }
_v2_down() {
  _dash_stop_group "${DASH_PID:-}"
  # the server's CLI children are stopped and joined above; the retry only
  # covers a slow filesystem
  local i; if [ -n "${T:-}" ]; then for i in 1 2 3 4 5; do rm -rf "$T" 2>/dev/null && break; sleep 0.3; done; rm -rf "$T"; fi
  DASH_PID=""; T=""; trap - EXIT
}
_v2_get() { curl -sf -m 20 "$@"; }
_v2_url() { printf 'http://127.0.0.1:%s/api/v2/%s' "$DASH_PORT" "$1"; }
_v2_act() { # <body> [extra curl args...]
  local b="$1"; shift
  curl -s -m 20 -o "$T/act.out" -w '%{http_code}' -X POST -H 'content-type: application/json' "$@" \
    -d "$b" "$(_v2_url act)"
}

test_v2_away_owner_and_terminal_change() {
  _v2_boot
  assert_eq "$(_v2_act '{"action":"afk.on"}' -H "x-cel-csrf: $TOKEN")" 200
  assert_eq "$(_v2_get "$(_v2_url home)" | jq '.away.on and (.away.since != null)')" true
  "$CEL_ROOT/bin/cel" afk off >/dev/null
  assert_eq "$(_v2_get "$(_v2_url home)" | jq '.away.on')" false
  printf '%s\n' '{"on":true,"until_epoch":1}' > "$CEL_AFK_STATE/state.json"
  assert_eq "$(_v2_get "$(_v2_url home)" | jq '.away.on')" false
  assert_eq "$(_v2_act '{"action":"afk.on"}' -H "x-cel-csrf: $TOKEN")" 200
  assert_eq "$(_v2_get "$(_v2_url home)" | jq '.away.on')" true
  assert_eq "$(_v2_act '{"action":"afk.off"}' -H "x-cel-csrf: $TOKEN")" 200
  assert_eq "$(_v2_get "$(_v2_url home)" | jq '.away.on')" false
  _v2_down
}

test_v2_away_refuses_agent_dashboard() {
  CEL_ROLE=lead _v2_boot
  assert_eq "$(_v2_act '{"action":"afk.on"}' -H "x-cel-csrf: $TOKEN")" 403
  assert_eq "$(_v2_act '{"action":"afk.off"}' -H "x-cel-csrf: $TOKEN")" 403
  _v2_down
}

test_v2_services_owner_stop() {
  _v2_boot
  assert_eq "$(_v2_act '{"action":"serve.stop","target":"shop-server"}' -H "x-cel-csrf: $TOKEN")" 400
  assert_contains "$(<"$T/act.out")" 'This server changed'
  assert_eq "$(_v2_act '{"action":"serve.stop","target":"shop-server","args":{"permanent":true}}' -H "x-cel-csrf: $TOKEN")" 200
  assert_eq "$(_v2_act '{"action":"serve.stop","target":"widget-preview"}' -H "x-cel-csrf: $TOKEN")" 200
  assert_eq "$(_v2_act '{"action":"serve.stop","target":"vite-old"}' -H "x-cel-csrf: $TOKEN")" 400
  assert_contains "$(<"$T/act.out")" 'Not a registered server'
  assert_contains "$(cat "$T/cel.log")" 'serve stop shop-server'
  assert_contains "$(cat "$T/cel.log")" 'serve preview widget#42 --stop'
  _v2_down
}

test_v2_services_agent_cannot_stop() {
  CEL_ROLE=lead _v2_boot
  assert_eq "$(_v2_act '{"action":"serve.stop","target":"shop-server"}' -H "x-cel-csrf: $TOKEN")" 403
  if grep -q 'serve stop' "$T/cel.log"; then return 1; fi
  _v2_down
}

test_v2_services_feed_includes_ledgered_and_unledgered_preview_memory() {
  _v2_boot
  local rows
  rows="$(_v2_get "$(_v2_url services)")"
  assert_eq "$(printf '%s' "$rows" | jq -r '.items[] | select(.name=="widget-preview") | [.kind,.memory_mb,.owner,.permanent] | @tsv')" "$(printf 'preview\t81\talpha-orch\tfalse')"
  assert_eq "$(printf '%s' "$rows" | jq -r '.items[] | select(.name=="shop-server") | [.kind,.memory_mb,.owner,.port,.permanent,.dir,.command] | @tsv')" "$(printf 'preview\t117\tshop-orch\t8090\ttrue\t/srv/shop\t/opt/shop/run')"
  assert_eq "$(printf '%s' "$rows" | jq -r '.items[] | select(.name=="vite-old") | [.kind,.memory_mb,.state] | @tsv')" "$(printf 'unledgered\t240\tunledgered')"
  assert_eq "$(printf '%s' "$rows" | jq -r '.items[] | select(.name=="widget-preview") | [.ref,.url,.last_request_at] | @tsv')" "$(printf 'widget#42\thttp://dev:5173\t1700000000')"
  assert_eq "$(printf '%s' "$rows" | jq '[.items[] | select(.kind=="preview")] | length')" 2
  assert_contains "$(cat "$T/cel.log")" "serve list --json"
  assert_contains "$(cat "$T/cel.log")" "serve adopt --json"
  _v2_down
}

test_v2_one_gh_pass_serves_merges_cycle_and_heat() {
  _v2_boot
  local m c h
  m="$(_v2_get "$(_v2_url 'merges?days=14')")"
  c="$(_v2_get "$(_v2_url cycle)")"
  h="$(_v2_get "$(_v2_url heat)")"
  assert_eq "$(printf '%s' "$m" | jq '[.days[].counts.widget // 0] | add')" "2"
  assert_eq "$(printf '%s' "$m" | jq '.days | length')" "14"
  assert_eq "$(printf '%s' "$c" | jq '.repos[0].prs')" "2"
  # open-to-merge: 10h and ~2.8h -> median of the two
  assert_eq "$(printf '%s' "$c" | jq '.repos[0].median_hours | floor')" "6"
  assert_eq "$(printf '%s' "$h" | jq '[.cells[][]] | add')" "2"
  assert_eq "$(printf '%s' "$h" | jq '.cells | length')" "7"
  assert_eq "$(grep -c -- '--state merged' "$T/gh.log")" "1"
  _v2_down
}

test_v2_activity_is_newest_first_and_paged() {
  _v2_boot
  local a; a="$(_v2_get "$(_v2_url 'activity?limit=50')")"
  local kinds; kinds="$(printf '%s' "$a" | jq -r '[.items[].kind] | unique | join(",")')"
  assert_contains "$kinds" "merge"
  assert_contains "$kinds" "decision"
  assert_contains "$kinds" "incident"
  # the retired delegation ledger's kinds are gone
  assert_eq "$(printf '%s' "$a" | jq '[.items[].kind | select(. == "worker" or . == "review")] | length')" "0"
  # sorted newest first
  assert_eq "$(printf '%s' "$a" | jq '[.items[].ts] == ([.items[].ts] | sort | reverse)')" "true"
  local first before p2
  first="$(_v2_get "$(_v2_url 'activity?limit=2')")"
  assert_eq "$(printf '%s' "$first" | jq '.items | length')" "2"
  before="$(printf '%s' "$first" | jq -r '.items[1].ts')"
  p2="$(_v2_get "$(_v2_url "activity?limit=2&before=$before")")"
  assert_eq "$(printf '%s' "$p2" | jq --arg b "$before" '[.items[].ts < $b] | all')" "true"
  _v2_down
}

test_v2_stuck_names_real_reasons_with_named_fixes() {
  _v2_boot
  local s; s="$(_v2_get "$(_v2_url stuck)")"
  # an open PR that conflicts is the one stuck reason the dashboard can see
  assert_eq "$(printf '%s' "$s" | jq -r '[.items[] | .ref + ":" + .reason] | join(",")')" "widget/ABC-3-clash:merge_conflict"
  # a fix is an action NAME, never a command line
  assert_eq "$(printf '%s' "$s" | jq '[.items[].fix.action | test("^stuck\\.[a-z_]+$")] | all')" "true"
  _v2_down
}

test_v2_since_counts_and_seen_is_per_browser_cookie() {
  _v2_boot
  local at s; at="$(_v2_ago 86400)"
  s="$(_v2_get "$(_v2_url "since?at=$at")")"
  assert_eq "$(printf '%s' "$s" | jq -c '.counts | [.merged, .decisions_new, .decisions_closed, .incidents]')" "[1,1,1,1]"
  assert_contains "$(printf '%s' "$s" | jq -r .at)" "${at%Z}"
  # no ?at: the server remembers when THIS cookie last looked
  local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -c "$T/jar" -b "$T/jar" -X POST \
    -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" "$(_v2_url seen)")" "200"
  s="$(curl -sf -m 20 -b "$T/jar" "$(_v2_url since)")"
  assert_eq "$(printf '%s' "$s" | jq '.counts.merged')" "0"
  [ "$(printf '%s' "$s" | jq -r .at)" \> "$(_v2_ago 120)" ] || { echo "seen not stored: $s" >&2; return 1; }
  # a different browser has its own mark
  s="$(_v2_get "$(_v2_url since)")"
  [ "$(printf '%s' "$s" | jq -r .at)" \< "$now" ] || { echo "cookie leaked: $s" >&2; return 1; }
  _v2_down
}

# The Activity page's feed: the classic activity rows with a backlog item added, newest first, each row
# saying what it is about; `new` counts the rows after the browser's last look.
test_v2_news_lists_what_happened_newest_first_and_counts_what_is_new() {
  _v2_boot; _v2_backlog_fixture
  sed -i "s|\"rank\":1}|\"rank\":1,\"created_at\":\"$(_v2_ago 1800)\"}|" "$T/backlog"
  _v2_wait_for 40 _v2_backlog_has_b1 || { echo "no backlog list"; _v2_down; return 1; }
  # a routine notice (cel decide notice) reaches the mail as a decision; it is news, not an ask
  printf '{"id":"1000000000000000009","ts":"%s","to":"root","from":"alpha-orch","kind":"decision","routine":true,"message":"Landed widget#7: add widget"}\n' "$(_v2_ago 400)" >> "$T/inbox/alpha.jsonl"
  local n; n="$(_v2_get "$(_v2_url "news?ws=alpha&at=$(_v2_ago 86400)")")"
  assert_eq "$(printf '%s' "$n" | jq -c '[.items[].kind] | unique')" '["added","ask","incident","landed","notice"]'
  assert_eq "$(printf '%s' "$n" | jq -c '[.items[] | select(.text | test("Landed widget#7")) | [.kind, .text]]')" '[["notice","Landed widget#7: add widget"]]'
  assert_eq "$(printf '%s' "$n" | jq -c '[.items[].ts] == ([.items[].ts] | sort | reverse)')" "true"
  assert_eq "$(printf '%s' "$n" | jq -c '.items[] | select(.kind == "added") | [.product, .item]')" '["widget","b1"]'
  # every merge is listed, newest first; only what happened after the mark counts as new: #6 merged 25 h ago
  assert_eq "$(printf '%s' "$n" | jq -c '.items[] | select(.kind == "landed") | [.repo, .number]')" "$(printf '%s\n%s' '["widget",7]' '["widget",6]')"
  assert_eq "$(printf '%s' "$n" | jq -c '.seen as $s | [.new > 0, .new == ([.items[] | select(.ts > $s)] | length), [.items[] | select(.number == 6) | .ts > $s]]')" '[true,true,[false]]'
  # a browser that looked a minute ago has only the newest row left to see
  assert_eq "$(_v2_get "$(_v2_url "news?ws=alpha&at=$(_v2_ago 60)")" | jq '.new')" "0"
  _v2_down
}

test_v2_load_reads_the_sample_ring() {
  _v2_boot
  local l; l="$(_v2_get "$(_v2_url 'load?hours=24')")"
  assert_eq "$(printf '%s' "$l" | jq -c '[.points[].load]')" "[1.5,2.5]"
  assert_eq "$(printf '%s' "$l" | jq '.threads > 0')" "true"
  _v2_down
}

test_v2_ws_all_spans_the_registry() {
  _v2_boot
  local l; l="$(_v2_get "$(_v2_url 'lanes?range=today&ws=all')")"
  assert_eq "$(printf '%s' "$l" | jq -r '[.workspaces[].ws] | join(",")')" "alpha,bundle"
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "$(_v2_url 'stuck?ws=nosuch')")" "400"
  _v2_down
}

test_v2_act_message_goes_to_the_inbox_never_a_pane() {
  _v2_boot
  : > "$T/herdr.argv"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %s/herdr.argv\nprintf "{}"\n' "$T" > "$T/bin/herdr"
  assert_eq "$(_v2_act '{"action":"message","target":"widget-orch","args":{"ws":"alpha","text":"hello widget","urgent":true,"kind":"ask"}}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "widget-orch" and .from == "dashboard") | .message' "$T/inbox/alpha.jsonl")" "[ask] hello widget"
  assert_eq "$(jq -r 'select(.to == "widget-orch" and .from == "dashboard") | .kind' "$T/inbox/alpha.jsonl")" "escalation"
  if grep -q 'prompt\|send-keys\|input' "$T/herdr.argv"; then echo "pane input used" >&2; return 1; fi
  # and the act is in the activity feed
  assert_contains "$(_v2_get "$(_v2_url 'activity?limit=5')" | jq -r '.items[].text')" "message to widget-orch"
  _v2_down
}

test_v2_act_refuses_unknown_action_csrf_and_host() {
  _v2_boot
  local body='{"action":"message","target":"widget-orch","args":{"ws":"alpha","text":"x"}}'
  assert_eq "$(_v2_act '{"action":"rm -rf","target":"x"}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_v2_act "$body")" "403"
  assert_eq "$(_v2_act "$body" -H "x-cel-csrf: $TOKEN" -H 'Host: evil.example')" "403"
  assert_eq "$(curl -s -o /dev/null -w '%{http_code}' "$(_v2_url act)")" "404"
  if jq -e 'select(.to == "widget-orch" and .message == "x")' "$T/inbox/alpha.jsonl" >/dev/null; then
    echo "a refused act was delivered" >&2; return 1
  fi
  _v2_down
}

test_v2_stuck_fix_mails_the_owning_orchestrator() {
  _v2_boot
  assert_eq "$(_v2_act '{"action":"stuck.merge_conflict","target":"widget/ABC-3-clash","args":{"ws":"alpha"}}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "widget-orch") | .message' "$T/inbox/alpha.jsonl")" "ABC-3-clash"
  assert_eq "$(_v2_act '{"action":"stuck.bogus","target":"widget/x","args":{"ws":"alpha"}}' -H "x-cel-csrf: $TOKEN")" "400"
  _v2_down
}

test_v2_existing_state_still_answers() {
  _v2_boot
  assert_eq "$(_v2_get "http://127.0.0.1:$DASH_PORT/api/state" | jq -r .workspace)" "alpha"
  _v2_down
}

# A target is a mailbox somebody reads - a main agent, a solo lane, a live
# reviewer, or root - and a stuck fix's repo is one the workspace declares.
# Anything else would mint a phantom mailbox.
test_v2_act_refuses_phantom_targets_and_repos() {
  _v2_boot
  assert_eq "$(_v2_act '{"action":"message","target":"nobody-here","args":{"ws":"alpha","text":"x"}}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_v2_act '{"action":"stuck.merge_conflict","target":"gadget/ABC-9-x","args":{"ws":"alpha"}}' -H "x-cel-csrf: $TOKEN")" "400"
  if jq -e 'select(.to == "nobody-here" or .to == "gadget-orch")' "$T/inbox/alpha.jsonl" >/dev/null; then
    echo "phantom mailbox written" >&2; return 1
  fi
  assert_eq "$(_v2_act '{"action":"message","target":"widget-orch","args":{"ws":"alpha","text":"hi orch"}}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_eq "$(_v2_act '{"action":"message","target":"root","args":{"ws":"alpha","text":"hi root"}}' -H "x-cel-csrf: $TOKEN")" "200"
  _v2_down
}

# The page names an orchestrator by its agent's alias (cel_alias_norm); the
# act door must accept exactly that name, and the fleet row's solo tag must
# land on it - for a repo or product whose declared name is not already one.
test_v2_orchestrators_are_known_by_their_canonical_alias() {
  _v2_boot
  printf 'name: bundle\nrepos:\n  - name: Gadget.App\n    url: git@github.com:bundle/gadget.git\nproducts:\n  - name: Thor Games\n    mode: solo\n    repos: [Gadget.App]\n' > "$T/bundle/workspace.yaml"
  printf '#!/usr/bin/env bash\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"gadget-app-orch\",\"agent\":\"omp\",\"agent_status\":\"idle\",\"cwd\":\"$T/bundle\",\"pane_id\":\"w0:p1\"},{\"name\":\"thor-games-orch\",\"agent\":\"omp\",\"agent_status\":\"idle\",\"cwd\":\"$T/bundle\",\"pane_id\":\"w0:p2\"}],\"workspaces\":[]}}'" > "$T/bin/herdr"
  local f; f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -r '[.orchestrators[] | .name + ":" + .mode] | sort | join(",")')" "gadget-app-orch:fleet,thor-games-orch:solo"
  local who
  for who in gadget-app-orch thor-games-orch; do
    assert_eq "$(_v2_act "{\"action\":\"message\",\"target\":\"$who\",\"args\":{\"ws\":\"bundle\",\"text\":\"hi $who\"}}" -H "x-cel-csrf: $TOKEN")" "200" \
      || { cat "$T/act.out"; _v2_down; return 1; }
    assert_eq "$(jq -r --arg w "$who" 'select(.to == $w and .from == "dashboard") | .message' "$T/inbox/bundle.jsonl")" "hi $who"
  done
  _v2_down
}

# A solo product, named so its agents' names are cel_alias_norm's and not the
# product's own ("Thor Games" -> thor-games-*): its main agent, two live
# lanes (ui working; api idle, standing on a branch with an open PR), a lane
# made but not running (docs), a reviewer in its review checkout, and three
# panes that only LOOK like one of them - a stranger in a lane's directory, a
# lane whose directory is gone, and a reviewer's name outside any review
# checkout.
_v2_solo_fixture() {
  SOLO="$T/bundle/.cel/solo/Thor Games"
  mkdir -p "$T/bundle/products/Thor Games" "$SOLO/lane-ui" "$SOLO/lane-api" "$SOLO/lane-docs" "$T/gitdirs/api" "$T/reviews/gadget-pr-10"
  printf 'name: bundle\nrepos:\n  - name: gadget\n    url: git@github.com:bundle/gadget.git\nproducts:\n  - name: Thor Games\n    mode: solo\n    repos: [gadget]\n' > "$T/bundle/workspace.yaml"
  printf 'gitdir: %s/gitdirs/api\n' "$T" > "$SOLO/lane-api/.git"
  printf 'ref: refs/heads/ABC-4-redo\n' > "$T/gitdirs/api/HEAD"
  jq -n --arg b "$T/bundle" --arg s "$SOLO" --arg r "$T/reviews" '{result: {agents: [
    {name: "thor-games-orch", agent: "omp", agent_status: "working", cwd: ($b + "/products/Thor Games"), pane_id: "w2:p1"},
    {name: "thor-games-ui", agent: "claude", agent_status: "working", cwd: ($s + "/lane-ui"), pane_id: "w2:p2"},
    {name: "thor-games-api", agent: "omp", agent_status: "idle", cwd: ($s + "/lane-api"), pane_id: "w2:p3"},
    {name: "gadget-pr-10-review", agent: "pi", agent_status: "working", cwd: ($r + "/gadget-pr-10"), pane_id: "w2:p4"},
    {name: "intruder", agent: "pi", agent_status: "working", cwd: ($s + "/lane-ui"), pane_id: "w2:p5"},
    {name: "thor-games-old", agent: "pi", agent_status: "working", cwd: ($s + "/lane-old (deleted)"), pane_id: "w2:p6"},
    {name: "gadget-pr-9-review", agent: "pi", agent_status: "working", cwd: ($b + "/../elsewhere/gadget-pr-9"), pane_id: "w2:p7"}],
    workspaces: [], panes: []}}' > "$T/agents.json"
  printf '#!/usr/bin/env bash\ncat %q\n' "$T/agents.json" > "$T/bin/herdr"
}

# Solo agents' and lanes' names do not end -orch: each is
# known by the directory and name cel gave it.
test_v2_solo_fleet_knows_agents_lanes_and_reviewers_by_identity() {
  _v2_boot; _v2_solo_fixture
  local f; f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -r '[.orchestrators[] | "\(.name)|\(.mode)|\(.product)|\(.lane // "-")|\(.status)"] | sort | join(",")')" \
    "thor-games-api|solo|Thor Games|api|idle,thor-games-orch|solo|Thor Games|-|working,thor-games-ui|solo|Thor Games|ui|working"
  # where a solo agent's pane stands on a branch, it says so, with that PR
  assert_eq "$(printf '%s' "$f" | jq -r '.orchestrators[] | select(.name == "thor-games-api") | "\(.branch) \(.repo)#\(.pr)"')" "ABC-4-redo gadget#10"
  assert_eq "$(printf '%s' "$f" | jq -r '[.reviewers[] | "\(.name)|\(.repo)#\(.pr)|\(.branch)|\(.status)"] | join(",")')" \
    "gadget-pr-10-review|gadget#10|ABC-4-redo|working"
  # a stranger in a lane's directory, a lane whose directory is gone, or a
  # reviewer's name outside its review checkout, is none of them
  assert_eq "$(printf '%s' "$f" | jq '[.orchestrators[], .reviewers[] | select(.name == "intruder" or .name == "thor-games-old" or .name == "gadget-pr-9-review")] | length')" "0"
  _v2_down
}

# A solo lane whose turn ended on an error: the fleet and the product show the
# error and when the turn ended, and its status is error, never working. The
# lane's Rex window reads the turn its sandbox reports, as the relay brings it in.
test_v2_solo_lane_whose_turn_ended_on_an_error_shows_the_error_not_working() {
  _v2_boot; _v2_solo_fixture
  local sb ended when f h
  export CEL_SANDBOX_FAKE_DIR="$T/fake" DOCKER_HOST="unix://$T/no-docker.sock"
  sb="$("$CEL_ROOT/bin/cel" sandbox create --provider fake --owner alice --workspace bundle --purpose agent --agent thor-games-docs 2>"$T/err" | jq -r .id)" \
    || { echo "create failed: $(cat "$T/err")"; _v2_down; return 1; }
  # The lane's Rex window, as lib/rex.sh records it: this test's own process stands in for its terminal.
  mkdir -p "$T/rex"
  jq -n --arg sb "$sb" --arg dir "$SOLO/lane-docs" --arg ws "$T/bundle" --arg start "$(awk '{print $22}' "/proc/$$/stat")" --argjson pid "$$" \
    '{name: "thor-games-docs", agent: "pi", cwd: $dir, role: "solo", workspace: $ws, repo: "", pr: "",
      pane_id: "rex/s1/b2", backend: "rex", rex_session: "s1", rex_block: "b2", rex_scope: "session",
      pid: $pid, pid_start: $start, agent_status: "working", sandbox: $sb}' >"$T/rex/thor-games-docs.json"
  # The turn its sandbox reports: it ended ten minutes ago, and the relay first saw it a minute and a half later.
  ended=$(( $(date +%s) - 600 ))
  jq --argjson e "$ended" '.session = {agent_status: "error", ts: $e, error: "Connection error.", seen_at: ($e + 90)}' \
    "$XDG_DATA_HOME/cel/sandbox/receipts/$sb.json" >"$T/receipt.json" && mv "$T/receipt.json" "$XDG_DATA_HOME/cel/sandbox/receipts/$sb.json" \
    || { echo "the receipt was not written"; _v2_down; return 1; }
  when="$(date -u -d "@$ended" +%Y-%m-%dT%H:%M:%S)"
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -r '.orchestrators[] | select(.name == "thor-games-docs") | "\(.status) \(.error.message) \(.error.since[0:19])"')" "error Connection error. $when" \
    || { _v2_down; return 1; }
  # the home feed's roster row and product lane carry the same error
  h="$(_v2_get "$(_v2_url 'home?ws=bundle')")"
  assert_eq "$(printf '%s' "$h" | jq -r '.agents[] | select(.name == "thor-games-docs") | .status')" "error" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -r '.products[] | select(.name == "Thor Games") | .lanes[] | select(.name == "thor-games-docs") | "\(.status) \(.error.message) \(.error.since[0:19])"')" "error Connection error. $when" \
    || { _v2_down; return 1; }
  _v2_down
}

# A restart changes who is running: the roster is read fresh after it, not
# served from the warm answer read before it (here and server.mjs's beneath).
test_v2_restart_forgets_the_warm_roster() {
  _v2_boot; _v2_solo_fixture
  local f; f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -r '.orchestrators[] | select(.name == "thor-games-api") | .status')" "idle" || { _v2_down; return 1; }
  printf '#!/usr/bin/env bash\njq %q %q > %q.n && mv %q.n %q\n' \
    '(.result.agents[] | select(.name == "thor-games-api") | .agent_status) = "working"' "$T/agents.json" "$T/agents.json" "$T/agents.json" "$T/agents.json" > "$T/on-run"
  chmod +x "$T/on-run"
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"thor-games-api","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200" || { _v2_down; return 1; }
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -r '.orchestrators[] | select(.name == "thor-games-api") | .status')" "working" || { _v2_down; return 1; }
  _v2_down
}

# Restart binds the exact agent named: lane B's own command, the product's
# main agent by its product - never the workspace's default orchestrator.
test_v2_solo_restart_binds_the_exact_product_or_lane() {
  _v2_boot; _v2_solo_fixture
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"thor-games-api","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"thor-games-orch","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200"
  # a made lane that is not running restarts the same way
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"thor-games-docs","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200"
  # a main agent with no product of its own: a declared repo's by --repo, the
  # workspace's own by the workspace alone
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"gadget-orch","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"bundle-orch","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_eq "$(cat "$T/run.log")" "$(printf '%s\n' \
    'agent start solo --workspace bundle --product Thor\ Games --lane api --restart ' \
    'agent start orchestrator --workspace bundle --product Thor\ Games --restart ' \
    'agent start solo --workspace bundle --product Thor\ Games --lane docs --restart ' \
    'agent start orchestrator --workspace bundle --repo gadget --restart ' \
    'agent start orchestrator --workspace bundle --restart ')"
  # nothing else is restartable: a reviewer, a stranger, a lane the workspace
  # never made, a lane of another workspace
  local who
  for who in gadget-pr-10-review intruder thor-games-nope; do
    assert_eq "$(_v2_act "{\"action\":\"orch.restart\",\"target\":\"$who\",\"args\":{\"ws\":\"bundle\"}}" -H "x-cel-csrf: $TOKEN")" "400"
  done
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"thor-games-api","args":{"ws":"alpha"}}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(wc -l < "$T/run.log" | tr -d ' ')" "5"
  _v2_down
}

# A lane's mailbox is one somebody reads - running or not - and so is a live
# reviewer's; a lane-shaped name the workspace never made is not.
test_v2_solo_message_reaches_lanes_and_reviewers() {
  _v2_boot; _v2_solo_fixture
  local who
  for who in thor-games-ui thor-games-docs gadget-pr-10-review; do
    assert_eq "$(_v2_act "{\"action\":\"message\",\"target\":\"$who\",\"args\":{\"ws\":\"bundle\",\"text\":\"hi $who\"}}" -H "x-cel-csrf: $TOKEN")" "200" \
      || { cat "$T/act.out"; return 1; }
    assert_eq "$(jq -r --arg w "$who" 'select(.to == $w and .from == "dashboard") | .message' "$T/inbox/bundle.jsonl")" "hi $who"
  done
  assert_eq "$(_v2_act '{"action":"message","target":"thor-games-nope","args":{"ws":"bundle","text":"x"}}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_v2_act '{"action":"message","target":"intruder","args":{"ws":"bundle","text":"x"}}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_v2_act '{"action":"message","target":"gadget-pr-9-review","args":{"ws":"bundle","text":"x"}}' -H "x-cel-csrf: $TOKEN")" "400"
  _v2_down
}

# A workspace whose product builds solo has its agents at work: each live one
# is a row of its own, from its own pane's samples, the live pane having the
# last word.
test_v2_solo_today_shows_live_agents() {
  _v2_boot; _v2_solo_fixture
  {
    printf '{"ts":"%s","load":1,"mem_pct":40,"swap_pct":2,"panes":[{"cwd":"%s/lane-ui","status":"blocked"}]}\n' "$(_v2_ago 1200)" "$SOLO"
    printf '{"ts":"%s","load":1,"mem_pct":40,"swap_pct":2,"panes":[{"cwd":"%s/lane-ui","status":"working"}]}\n' "$(_v2_ago 300)" "$SOLO"
  } >> "$T/state/samples.jsonl"
  local l; l="$(_v2_get "$(_v2_url 'lanes?range=3d&ws=bundle')")"
  assert_eq "$(printf '%s' "$l" | jq -r '[.workspaces[0].lanes[] | "\(.agent)|\(.kind)|\(.lane // "-")"] | sort | join(",")')" \
    "thor-games-api|lane|api,thor-games-orch|solo|-,thor-games-ui|lane|ui"
  assert_eq "$(printf '%s' "$l" | jq -r '.workspaces[0].lanes[] | select(.agent == "thor-games-ui") | [.segments[].state] | join(",")')" "waiting,running"
  assert_eq "$(printf '%s' "$l" | jq -r '.workspaces[0].lanes[] | select(.agent == "thor-games-api") | "\(.branch)#\(.pr)"')" "ABC-4-redo#10"
  # every live row reaches now, in the live pane's own state
  assert_eq "$(printf '%s' "$l" | jq -r '.now as $now | [.workspaces[0].lanes[] | .segments[-1].to == $now] | all')" "true"
  assert_eq "$(printf '%s' "$l" | jq -r '.workspaces[0].lanes[] | select(.agent == "thor-games-orch") | .segments[-1].state')" "running"
  # and today, the card's own range, shows the active solo agent
  l="$(_v2_get "$(_v2_url 'lanes?range=today&ws=bundle')")"
  assert_eq "$(printf '%s' "$l" | jq -r '[.workspaces[0].lanes[].agent] | index("thor-games-orch") != null')" "true"
  _v2_down
}

# Parallel cold requests share ONE gh fetch, and a failed gh call is not
# cached - the next request tries again.
test_v2_gh_pass_is_shared_in_flight_and_failures_are_not_cached() {
  _v2_boot
  # slow the stub so the four requests overlap while it runs
  sed -i 's|^esac$|esac; sleep 1|' "$T/bin/gh"
  # the boot-time warm-up may already be in flight; let it land, then go cold
  sleep 2; : > "$T/gh.log"; kill -USR2 "$DASH_PID"; sleep 0.3
  local pids=() f
  for f in merges cycle heat merges; do curl -s -m 20 -o /dev/null "$(_v2_url "$f")" & pids+=($!); done
  wait "${pids[@]}"
  assert_eq "$(grep -c -- '--state merged' "$T/gh.log")" "1"
  _v2_down
  # boot with a failing gh (the warm-up fails too), then heal it and ask again
  _v2_boot_failing_gh
  assert_eq "$(curl -sf -m 20 "$(_v2_url merges)" | jq '[.days[].counts.widget // 0] | add')" "0"
  cp "$T/bin/gh.ok" "$T/bin/gh"
  assert_eq "$(curl -sf -m 20 "$(_v2_url merges)" | jq '[.days[].counts.widget // 0] | add')" "2"
  _v2_down
}

# The dashboard's own action log is a ring, not a growing file.
test_v2_activity_log_is_bounded() {
  _v2_boot
  local i
  for i in $(seq 1 8); do
    _v2_act '{"action":"message","target":"root","args":{"ws":"alpha","text":"n'"$i"'"}}' -H "x-cel-csrf: $TOKEN" >/dev/null
  done
  [ "$(wc -l < "$T/state/dash-activity.jsonl")" -le 5 ] || { echo "activity log unbounded: $(wc -l < "$T/state/dash-activity.jsonl")" >&2; return 1; }
  assert_contains "$(tail -1 "$T/state/dash-activity.jsonl")" "message to root"
  _v2_down
}

# The fleet feed covers every workspace in scope; a pane in a herdr worktree
# is no agent the dashboard lists (the fan-out workers it named are retired).
test_v2_fleet_lists_orchestrators_and_prs_across_workspaces() {
  _v2_boot
  printf '#!/usr/bin/env bash\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"alpha-orch\",\"agent\":\"omp\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"},{\"name\":\"bundle-orch\",\"agent\":\"omp\",\"agent_status\":\"idle\",\"cwd\":\"$T/bundle\",\"pane_id\":\"w0:p2\"},{\"name\":\"widget-abc-1\",\"agent\":\"pi\",\"agent_status\":\"blocked\",\"cwd\":\"$T/wt/widget-ok\",\"pane_id\":\"w1:p1\"},{\"name\":\"stranger\",\"agent\":\"pi\",\"agent_status\":\"idle\",\"cwd\":\"/elsewhere\",\"pane_id\":\"w9:p1\"}],\"workspaces\":[]}}'" > "$T/bin/herdr"
  local f; f="$(_v2_get "$(_v2_url 'fleet?ws=all')")"
  assert_eq "$(printf '%s' "$f" | jq -r '[.orchestrators[] | .name + "@" + .ws + ":" + .status] | sort | join(",")')" "alpha-orch@alpha:working,bundle-orch@bundle:idle"
  assert_eq "$(printf '%s' "$f" | jq 'has("workers")')" "false"
  assert_eq "$(printf '%s' "$f" | jq -r '[.prs[] | .repo + "#" + (.number|tostring) + "@" + .ws] | sort | join(",")')" "widget#10@alpha,widget#9@alpha"
  assert_eq "$(printf '%s' "$f" | jq -r '.prs[] | select(.number == 10) | .review')" "CHANGES_REQUESTED"
  # one workspace: only its own
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -r '[.orchestrators[].name] | join(",")')" "bundle-orch"
  assert_eq "$(printf '%s' "$f" | jq '.prs | length')" "0"
  _v2_down
}

# The app's home: one answer joining the roster, `cel fleet --json`, the gh
# pass, decisions and `cel quota` - per product its agent (with the model,
# start and unread mail only `cel fleet` knows), its other agents, its PRs
# and its worktree count. Polled until nothing is still loading.
_v2_home() { # <query> -> the first answer with nothing loading
  local h i
  for i in $(seq 1 60); do
    h="$(_v2_get "$(_v2_url "home?$1")")"
    [ "$(printf '%s' "$h" | jq -c .loading)" = "[]" ] && { printf '%s' "$h"; return 0; }
    sleep 0.5
  done
  echo "home still loading: $h" >&2; return 1
}
test_v2_a_pr_is_green_only_when_every_check_passed() {
  local got
  got="$(node --input-type=module -e "
    import { checksOf } from '$CEL_ROOT/tools/dash/forge.mjs';
    const ok = { status: 'COMPLETED', conclusion: 'SUCCESS' };
    const out = {};
    for (const c of ['CANCELLED', 'TIMED_OUT', 'ACTION_REQUIRED', 'STARTUP_FAILURE', 'STALE', 'FAILURE', 'ERROR', 'SOMETHING_NEW'])
      out[c] = checksOf([ok, { status: 'COMPLETED', conclusion: c }]);
    out.passed = checksOf([ok, { conclusion: 'NEUTRAL' }, { conclusion: 'SKIPPED' }, { state: 'SUCCESS' }]);
    out.running = checksOf([ok, { status: 'IN_PROGRESS', conclusion: null }]);
    out.expected = checksOf([ok, { state: 'EXPECTED' }]);
    out.none = checksOf([]); out.unread = checksOf(null);
    console.log(JSON.stringify(out));")"
  assert_eq "$got" '{"CANCELLED":"failing","TIMED_OUT":"failing","ACTION_REQUIRED":"failing","STARTUP_FAILURE":"failing","STALE":"failing","FAILURE":"failing","ERROR":"failing","SOMETHING_NEW":"pending","passed":"green","running":"pending","expected":"pending","none":"none","unread":"unknown"}'
}
# A Forgejo PR's list carries no checks: each open one's are read from its head's
# combined status (`cel pr checks`) and told as green, failing, pending, none - or
# unknown when they cannot be read or are for another head.
test_v2_a_forgejo_prs_checks_are_read_from_its_head_status() {
  _v2_boot
  printf 'name: bundle\nrepos:\n  - {name: tool, url: "git@forge.example.invalid:team/tool.git", forge: forgejo, host: forge.example.invalid}\n' > "$T/bundle/workspace.yaml"
  local sha other
  sha="$(printf 'a%.0s' $(seq 1 40))" other="$(printf 'b%.0s' $(seq 1 40))"
  mv "$T/bin/cel" "$T/bin/cel.base"
  cat >"$T/bin/cel" <<EOF
#!/usr/bin/env bash
row() { printf '{"number":%s,"title":"pr %s","state":"open","head_ref":"T-%s","head_sha":"$sha","draft":false,"mergeable":"clean","updated_at":"2026-12-02T00:00:00Z","url":"https://forge.example.invalid/team/tool/pulls/%s"}' "\$1" "\$1" "\$1" "\$1"; }
if [ "\$1 \$2 \$3" = "pr list tool" ] && [ "\$4" = open ]; then
  printf '['; for n in 21 22 23 24 25 26; do [ \$n = 21 ] || printf ','; row \$n; done; printf ']'; exit 0
fi
if [ "\$1 \$2" = "pr checks" ]; then
  h="$sha"
  case "\$3" in
    tool#21) c='[{"name":"gate","status":"completed","conclusion":"success"},{"name":"lint","status":"completed","conclusion":"success"}]' ;;
    tool#22) c='[{"name":"gate","status":"completed","conclusion":"success"},{"name":"lint","status":"completed","conclusion":"failure"}]' ;;
    tool#23) c='[]' ;;
    tool#24) c='[{"name":"gate","status":"in_progress","conclusion":null}]' ;;
    tool#26) c='[{"name":"gate","status":"completed","conclusion":"success"}]'; h="$other" ;;
    *) echo "forge pr_checks: connection refused" >&2; exit 1 ;;
  esac
  printf '{"head_sha":"%s","base_ref":"main","checks":%s,"required":[],"protection":"unknown"}' "\$h" "\$c"; exit 0
fi
exec "$T/bin/cel.base" "\$@"
EOF
  chmod +x "$T/bin/cel"
  local f
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -c '[.prs[] | [.number, .checks]] | sort')" '[[21,"green"],[22,"failing"],[23,"none"],[24,"pending"],[25,"unknown"],[26,"unknown"]]'
  _v2_down
}
test_v2_a_land_all_whose_land_throws_ends_and_lets_the_next_one_start() {
  local got
  got="$(node --input-type=module -e "
    import { createActions } from '$CEL_ROOT/tools/dash/actions.mjs';
    const a = createActions({ bin: 'cel', workspaces: () => ['alpha'], withheldPr: async () => false, env: {}, runCelFn: async () => { throw new Error('spawn cel ENOENT'); } });
    const call = async (method) => { let code, body; const res = { writeHead(c) { code = c; return this; }, end(b) { body = b; } };
      await a.handle({ url: '/api/actions/land-all', method }, res, async () => ({ prs: [{ ws: 'alpha', repo: 'widget', number: 7 }] })); return [code, body]; };
    const first = await call('POST'); await new Promise((r) => setTimeout(r, 50));
    const [, read] = await call('GET'); const run = JSON.parse(read).run;
    const second = await call('POST');
    console.log(JSON.stringify([first[0], run.done, run.prs[0].state, run.prs[0].said, second[0]]));")"
  assert_eq "$got" '[202,true,"refused","cel pr land could not be run: spawn cel ENOENT",202]'
}
test_v2_home_joins_products_agents_prs_needs_and_usage() {
  _v2_boot
  printf '#!/usr/bin/env bash\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-orch\",\"agent\":\"omp\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"},{\"name\":\"stranger\",\"agent\":\"pi\",\"agent_status\":\"idle\",\"cwd\":\"/elsewhere\",\"pane_id\":\"w9:p1\"}],\"workspaces\":[]}}'" > "$T/bin/herdr"
  local h
  h="$(_v2_home 'ws=all')" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '.workspaces, .registry')" "$(printf '["alpha","bundle"]\n["alpha","bundle"]')"
  assert_eq "$(printf '%s' "$h" | jq -c '.unavailable')" "[]"
  assert_eq "$(printf '%s' "$h" | jq -c '[.products[] | {ws, name, repos, worktrees, agent: .agent.name, status: .agent.status, model: .agent.model, unread: .agent.unread, open: .prs.open, changes: .prs.changes, conflicting: .prs.conflicting}]')" \
    '[{"ws":"alpha","name":"widget","repos":["widget"],"worktrees":3,"agent":"widget-orch","status":"working","model":"gw/claude-opus","unread":2,"open":2,"changes":1,"conflicting":1}]'
  assert_eq "$(printf '%s' "$h" | jq -c '[.agents[] | {name, product, role, status, runtime, since}]')" \
    "$(jq -nc --arg s "$(date -u -d @1795000000 +%Y-%m-%dT%H:%M:%S.000Z)" '[{name:"widget-orch",product:"widget",role:"product agent",status:"working",runtime:"omp",since:$s}]')"
  assert_eq "$(printf '%s' "$h" | jq -r '[.prs[] | .repo + "#" + (.number|tostring) + ":" + .product] | sort | join(",")')" "widget#10:widget,widget#9:widget"
  # each PR's checks at its head, from its rollup: what Land all offers by (only a green one)
  assert_eq "$(printf '%s' "$h" | jq -c '[.prs[] | [.number, .checks]] | sort')" '[[9,"failing"],[10,"green"]]'
  assert_eq "$(printf '%s' "$h" | jq -c '.needsYou | {total, urgent}')" '{"total":0,"urgent":0}'
  assert_eq "$(printf '%s' "$h" | jq -r '.usage.groups[0].accounts[0].who + " " + (.usage.groups[0].accounts[0].windows[0].used_pct|tostring)')" "alpha@example.invalid 40"
  assert_eq "$(printf '%s' "$h" | jq -c '.box | {total_mb, used_pct, agents_rss_mb}')" '{"total_mb":8192,"used_pct":40,"agents_rss_mb":1024}'
  assert_contains "$(cat "$T/cel.log")" "fleet --json"
  # one workspace: only its own
  h="$(_v2_home 'ws=bundle')" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '[.workspaces, (.products | length), (.prs | length)]')" '[["bundle"],0,0]'
  _v2_down
}
# The Agents screen's roster is every agent on the box, not only identity's placed ones: a workspace's lead is placed in
# its workspace, core is the box's own, and the box-wide view takes them both; a workspace's view takes only its own. Each
# placed agent says what cel says it runs in and bills (host, memory, pool). A row with no role is still no agent of the box.
test_v2_home_roster_places_leads_and_core_with_their_host_memory_and_pool() {
  _v2_boot
  printf '#!/usr/bin/env bash\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-orch\",\"agent\":\"omp\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"},{\"name\":\"widget-lead\",\"role\":\"lead\",\"product\":\"widget\",\"agent\":\"omp\",\"agent_status\":\"idle\",\"cwd\":\"$T/alpha/.cel/leads/widget\",\"pane_id\":\"w0:p3\"},{\"name\":\"core\",\"role\":\"core\",\"agent\":\"pi\",\"agent_status\":\"idle\",\"cwd\":\"$T/core\",\"pane_id\":\"w0:p4\"},{\"name\":\"stranger\",\"agent\":\"pi\",\"agent_status\":\"idle\",\"cwd\":\"/elsewhere\",\"pane_id\":\"w9:p1\"}],\"workspaces\":[]}}'" > "$T/bin/herdr"
  local h
  h="$(_v2_home 'ws=all')" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '[.agents[] | {name, ws, product, role, host}] | sort_by(.name)')" \
    '[{"name":"core","ws":"box","product":null,"role":"core","host":"box"},{"name":"widget-lead","ws":"alpha","product":"widget","role":"lead","host":"box"},{"name":"widget-orch","ws":"alpha","product":"widget","role":"product agent","host":"box"}]' || { _v2_down; return 1; }
  # the test's folders hold no process, so its memory is not reported (null), never zero; the warm resources read
  # is what the page shows once cel has answered, and no answer reads as not reported
  assert_eq "$(printf '%s' "$h" | jq -c '[.agents[] | select(.name == "widget-lead") | .memory_mb, .pool_applied]')" '[null,false]' || { _v2_down; return 1; }
  h="$(_v2_home 'ws=alpha')" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '[.agents[].name] | sort')" '["widget-lead","widget-orch"]' || { _v2_down; return 1; }
  _v2_down
}
# The leads and core beside the solo fixture's agents: the standing agents the Agents screen restarts by cel's own verbs.
# A lead's receipt names no product: it stands in <ws>/.cel/products/<product>/lead, which does.
_v2_standing_fixture() {
  jq --arg b "$T/bundle" --arg a "$T/alpha" '.result.agents += [
    {name: "thor-games-lead", role: "lead", agent: "omp", agent_status: "idle", cwd: ($b + "/.cel/products/Thor Games/lead"), pane_id: "w2:p8"},
    {name: "widget-lead", role: "lead", agent: "omp", agent_status: "idle", cwd: ($a + "/.cel/products/widget/lead"), pane_id: "w2:p10"},
    {name: "core", role: "core", agent: "pi", agent_status: "idle", cwd: "/core-home", pane_id: "w2:p9"}]' "$T/agents.json" > "$T/agents.json.n" && mv "$T/agents.json.n" "$T/agents.json"
  # herdr says who it was asked to focus
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\ncat %q\n' "$T/herdr.argv" "$T/agents.json" > "$T/bin/herdr"
}
# Each act from the Agents screen is one cel verb: a lead restarts by `cel agent restart lead` for its product, core by
# `cel agent restart core`, and a PR's reviewer stops by `cel agent stop reviewer`; nothing else stops by name.
test_v2_agents_restart_and_stop_go_through_cels_own_verbs() {
  _v2_boot; _v2_solo_fixture; _v2_standing_fixture
  # the lead is its product's, from its folder
  assert_eq "$(_v2_home 'ws=bundle' | jq -r '.agents[] | select(.name == "thor-games-lead") | "\(.ws) \(.product) \(.role)"')" "bundle Thor Games lead" || { _v2_down; return 1; }
  # another workspace's lead is not this workspace's to restart
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"widget-lead","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "400" || { _v2_down; return 1; }
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"thor-games-lead","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200" || { _v2_down; return 1; }
  assert_eq "$(_v2_act '{"action":"orch.restart","target":"core","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200" || { _v2_down; return 1; }
  assert_eq "$(_v2_act '{"action":"agent.stop","target":"gadget-pr-10-review","args":{"ws":"bundle"}}' -H "x-cel-csrf: $TOKEN")" "200" || { _v2_down; return 1; }
  local who
  for who in thor-games-orch thor-games-api thor-games-lead core intruder; do
    assert_eq "$(_v2_act "{\"action\":\"agent.stop\",\"target\":\"$who\",\"args\":{\"ws\":\"bundle\"}}" -H "x-cel-csrf: $TOKEN")" "400" || { _v2_down; return 1; }
  done
  assert_eq "$(cat "$T/run.log")" "$(printf '%s\n' \
    'agent restart lead --product Thor\ Games --workspace bundle ' \
    'agent restart core ' \
    'agent stop reviewer gadget#10 --workspace bundle ')" || { _v2_down; return 1; }
  _v2_down
}
# An act is the owner's: a dashboard an agent started refuses every one the Agents screen offers - Message, Restart,
# Stop and Attach - and sends no mail, starts, restarts or stops nothing and focuses no pane.
test_v2_act_refuses_a_dashboard_an_agent_started() {
  export CEL_ROLE=widget-orch
  _v2_boot
  unset CEL_ROLE
  _v2_solo_fixture; _v2_standing_fixture
  local body
  for body in '{"action":"message","target":"thor-games-orch","args":{"ws":"bundle","text":"hello"}}' \
    '{"action":"orch.restart","target":"thor-games-orch","args":{"ws":"bundle"}}' \
    '{"action":"orch.restart","target":"core","args":{"ws":"bundle"}}' \
    '{"action":"agent.stop","target":"gadget-pr-10-review","args":{"ws":"bundle"}}'; do
    assert_eq "$(_v2_act "$body" -H "x-cel-csrf: $TOKEN")" "403" || { _v2_down; return 1; }
    assert_contains "$(cat "$T/act.out")" "this dashboard is an agent's (CEL_ROLE=widget-orch)" || { _v2_down; return 1; }
  done
  assert_eq "$(curl -s -m 20 -o "$T/focus.out" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d '{"pane":"w2:p1"}' "http://127.0.0.1:$DASH_PORT/api/focus")" "403" || { _v2_down; return 1; }
  assert_contains "$(cat "$T/focus.out")" "nothing focused" || { _v2_down; return 1; }
  if grep -q 'inbox send' "$T/cel.log" 2>/dev/null; then echo "an agent's dashboard sent mail"; _v2_down; return 1; fi
  if [ -s "$T/run.log" ]; then echo "an agent's dashboard ran: $(cat "$T/run.log")"; _v2_down; return 1; fi
  if grep -q 'pane focus' "$T/herdr.argv" 2>/dev/null; then echo "an agent's dashboard focused a pane"; _v2_down; return 1; fi
  _v2_down
}

# A repo gh cannot list is named, never drawn as a repo with no PRs.
test_v2_home_names_a_repo_gh_cannot_list() {
  _v2_boot_failing_gh
  local h
  h="$(_v2_home 'ws=alpha')" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '.unavailable')" '["prs:widget"]'
  _v2_down
}

# Each repo is read the way cel reads it: GitHub as the workspace's own
# account (github.user's token in GH_TOKEN, never the box's login), Forgejo
# through `cel pr list`. A repo no declared account can read is named with
# why, and never takes the other repos' PRs down with it.
_v2_bundle_forges() {
  printf 'name: bundle\ngithub: {user: bot}\nrepos:\n  - {name: fine, url: "git@github.com:bundle/fine.git"}\n  - {name: secret, url: "git@github.com:bundle/secret.git"}\n  - {name: tool, url: "git@forge.example.invalid:team/tool.git", forge: forgejo, host: forge.example.invalid}\n  - {name: locked, url: "git@forge.example.invalid:team/locked.git", forge: forgejo, host: forge.example.invalid}\n' > "$T/bundle/workspace.yaml"
  mv "$T/bin/gh" "$T/bin/gh.base"
  cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
if [ "\$1 \$2 \$3" = "auth token --user" ]; then [ -e "$T/bot-out" ] && exit 1; printf 'tok-%s\n' "\$4"; exit 0; fi
printf '%s %s\n' "\${GH_TOKEN:-none}" "\$*" >> "$T/gh-token.log"
case "\$*" in
  *bundle/fine*--state\ open*) printf '[{"number":3,"title":"fine pr","url":"https://example.invalid/pr/3","headRefName":"F-3","mergeable":"MERGEABLE","reviewDecision":"","updatedAt":"2026-12-01T00:00:00Z","isDraft":false}]' ;;
  *bundle/fine*) printf '[]' ;;
  *bundle/secret*) echo "GraphQL: Could not resolve to a Repository with the name 'bundle/secret'. (repository)" >&2; exit 1 ;;
  *) exec "$T/bin/gh.base" "\$@" ;;
esac
EOF
  mv "$T/bin/cel" "$T/bin/cel.base"
  cat >"$T/bin/cel" <<EOF
#!/usr/bin/env bash
if [ "\$1 \$2" = "pr list" ]; then
  printf '%s\n' "\$*" >> "$T/cel-pr.log"
  case "\$3 \$4" in
    "tool open") printf '[{"number":7,"title":"tool pr","state":"open","head_ref":"T-7","draft":false,"mergeable":"conflicting","updated_at":"2026-12-02T00:00:00Z","url":"https://forge.example.invalid/team/tool/pulls/7"}]'; exit 0 ;;
    "tool merged") printf '[{"number":6,"title":"tool done","state":"merged","head_ref":"T-6","created_at":"%s","merged_at":"%s","url":"https://forge.example.invalid/team/tool/pulls/6"}]' "$(_v2_ago 90000)" "$(_v2_ago 3600)"; exit 0 ;;
    locked\ *) echo "forge: no Forgejo API token for forge.example.invalid - create one in Forgejo (Settings > Applications) and save it to ~/.config/cel/forge/forge.example.invalid.token with mode 600" >&2; exit 1 ;;
    flaky\ *) echo "forge pr_list: connection refused" >&2; exit 1 ;;
    hung\ *) sleep 30; printf '[]'; exit 0 ;;
  esac
fi
exec "$T/bin/cel.base" "\$@"
EOF
  chmod +x "$T/bin/gh" "$T/bin/cel"
}
test_v2_prs_are_read_per_forge_as_the_workspace_account() {
  _v2_boot
  _v2_bundle_forges
  local f m
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -c '[.prs[] | [.repo, .number, .title, .mergeable]] | sort')" '[["fine",3,"fine pr","MERGEABLE"],["tool",7,"tool pr","CONFLICTING"]]'
  assert_eq "$(printf '%s' "$f" | jq -c '[.unreadable[] | [.repo, .reason]] | sort')" \
    "[[\"locked\",\"no account with access: no Forgejo API token for forge.example.invalid - create one in Forgejo (Settings > Applications) and save it to ~/.config/cel/forge/forge.example.invalid.token with mode 600\"],[\"secret\",\"no account with access: gh account 'bot' cannot read it\"]]"
  # gh ran as the declared account, for every GitHub repo
  assert_eq "$(grep ' --repo bundle/' "$T/gh-token.log" | awk '{print $1}' | sort -u)" "tok-bot"
  assert_contains "$(cat "$T/cel-pr.log")" "pr list tool open --workspace bundle --json"
  # merges read the same way; the repo with no access is counted as such
  m="$(_v2_get "$(_v2_url 'merges?ws=bundle&days=7')")"
  assert_eq "$(printf '%s' "$m" | jq -c '[.days[].counts.tool // 0] | add')" "1"
  assert_eq "$(printf '%s' "$m" | jq -c '.no_access | sort')" '["locked","secret"]'
  _v2_down
}
# The home names each repo it could not list, with why.
test_v2_home_says_why_a_repo_is_unreadable() {
  _v2_boot
  _v2_bundle_forges
  local h
  h="$(_v2_home 'ws=bundle')" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '.unavailable | sort')" '["prs:locked","prs:secret"]'
  assert_eq "$(printf '%s' "$h" | jq -r '.reasons["prs:secret"]')" "no account with access: gh account 'bot' cannot read it"
  assert_contains "$(printf '%s' "$h" | jq -r '.reasons["prs:locked"]')" "no account with access: no Forgejo API token for forge.example.invalid"
  assert_eq "$(printf '%s' "$h" | jq -c '[.prs[].repo] | sort')" '["fine","tool"]'
  _v2_down
}
test_v2_prs_say_the_declared_account_is_not_logged_in() {
  _v2_boot
  _v2_bundle_forges
  touch "$T/bot-out"
  local f
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -c '[.prs[].repo]')" '["tool"]'
  assert_eq "$(printf '%s' "$f" | jq -r '.unreadable[] | select(.repo == "fine") | .reason')" \
    "no account with access: gh account 'bot' is not logged in on this box"
  # never the box's own login instead
  if grep -q ' --repo bundle/' "$T/gh-token.log" 2>/dev/null; then echo "gh ran without the declared account: $(cat "$T/gh-token.log")"; _v2_down; return 1; fi
  _v2_down
}

# With no github.user declared, a repo is read as the box's gh login - cel's
# own rule for every gh call - and a refusal says so.
test_v2_prs_without_a_declared_account_read_as_the_box_login() {
  _v2_boot
  mv "$T/bin/gh" "$T/bin/gh.base"
  printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "${GH_TOKEN:-none}" "$*" >> "%s/gh-token.log"\ncase "$*" in *alpha/widget*) echo "GraphQL: Could not resolve to a Repository" >&2; exit 1;; esac\nexec "%s/bin/gh.base" "$@"\n' "$T" "$T" > "$T/bin/gh"
  chmod +x "$T/bin/gh"
  local f
  f="$(_v2_get "$(_v2_url 'fleet?ws=alpha')")"
  assert_eq "$(printf '%s' "$f" | jq -r '.unreadable[0].reason')" "no account with access: the box's gh login (no github.user declared) cannot read it"
  assert_eq "$(grep ' --repo alpha/widget' "$T/gh-token.log" | awk '{print $1}' | sort -u)" "none"
  _v2_down
}

# A failed read is not asked again for a while; a hung repo is `reading`
# while the others answer at once.
test_v2_a_failed_repo_read_is_negative_cached() {
  export CEL_DASH_DEGRADED_RETRY_MS=1
  _v2_boot
  _v2_bundle_forges
  printf '  - {name: flaky, url: "git@forge.example.invalid:team/flaky.git", forge: forgejo, host: forge.example.invalid}\n' >> "$T/bundle/workspace.yaml"
  local f
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -r '.unreadable[] | select(.repo == "flaky") | .reason')" "unavailable"
  sleep 0.2
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  assert_eq "$(printf '%s' "$f" | jq -r '.unreadable[] | select(.repo == "flaky") | .reason')" "unavailable"
  assert_eq "$(grep -c 'pr list flaky open' "$T/cel-pr.log")" "1"
  _v2_down
}
test_v2_one_hung_repo_does_not_hold_the_others() {
  export CEL_DASH_REPO_BUDGET_MS=1500
  _v2_boot
  _v2_bundle_forges
  printf '  - {name: hung, url: "git@forge.example.invalid:team/hung.git", forge: forgejo, host: forge.example.invalid}\n' >> "$T/bundle/workspace.yaml"
  local f t0 dt h
  t0="$(date +%s%N)"
  f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  dt=$(( ($(date +%s%N) - t0) / 1000000 ))
  [ "$dt" -lt 12000 ] || { echo "fleet waited ${dt} ms on a hung repo"; _v2_down; return 1; }
  # on a slow runner a good repo can take longer than the budget too: it comes with a later ask, the hung one never
  local i; for i in $(seq 1 20); do
    [ "$(printf '%s' "$f" | jq '.prs | length')" -ge 2 ] && break
    sleep 0.5; f="$(_v2_get "$(_v2_url 'fleet?ws=bundle')")"
  done
  assert_eq "$(printf '%s' "$f" | jq -c '[.prs[].repo] | sort')" '["fine","tool"]'
  assert_eq "$(printf '%s' "$f" | jq -c '[.reading[].repo]')" '["hung"]'
  h="$(_v2_get "$(_v2_url 'home?ws=bundle')")"
  assert_contains "$(printf '%s' "$h" | jq -c '.loading')" '"prs:hung"'
  _v2_down
}

# A managed Rex agent exactly as lib/rex.sh records one: a receipt naming a
# live process (this test's own shell, by pid and start time), so
# cel_agent_list - `cel agent list --json` - lists it beside Herdr's agents.
_v2_rex() { # <name> <runtime> <status> <cwd> <wsdir> <role> [extra json object]
  local start x="${7:-}"
  [ -n "$x" ] || x='{}'
  start="$(. "$CEL_ROOT/lib/rex.sh" && _rex_pid_start "$$")" || return 1
  mkdir -p "$CEL_REX_STATE"
  jq -n --arg n "$1" --arg a "$2" --arg s "$3" --arg c "$4" --arg w "$5" --arg r "$6" \
    --argjson pid "$$" --arg ps "$start" --argjson x "$x" \
    '{name: $n, agent: $a, agent_status: $s, cwd: $c, workspace: $w, role: $r, backend: "rex",
      rex_session: ("session:" + $n), rex_block: "block:1", pane_id: ("rex/session:" + $n + "/block:1"),
      pid: $pid, pid_start: $ps} + $x' > "$CEL_REX_STATE/$1.json"
}

# The roster is every live agent whatever terminal holds it - Herdr's and each
# managed Rex session's, `cel agent list --json` - never `herdr agent list`
# alone, which left every Rex agent off the dashboard. A Rex orchestrator, lane
# and reviewer are listed beside a Herdr orchestrator, each in its own
# workspace and saying which backend holds it; a Herdr-only control (focus a
# pane) is refused for a Rex address and still works for a Herdr one.
test_v2_rex_agents_are_orchestrators_lanes_reviewers_and_workspaces() {
  _v2_boot
  mkdir -p "$T/alpha/.cel/solo/widget/lane-ui" "$T/reviews/widget-pr-9" "$T/core" "$T/alpha/.cel/teams/feat"
  cat > "$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/herdr.argv"
printf '%s\n' '{"result":{"agents":[{"name":"alpha-orch","agent":"omp","agent_status":"working","cwd":"$T/alpha","pane_id":"w0:p1","workspace_id":"w0"}],"workspaces":[]}}'
EOF
  _v2_rex bundle-orch omp idle "$T/bundle" "$T/bundle" orchestrator
  _v2_rex widget-ui claude working "$T/alpha/.cel/solo/widget/lane-ui" "$T/alpha" solo
  _v2_rex widget-pr-9-review pi working "$T/reviews/widget-pr-9" "$T/alpha" reviewer '{"repo":"widget","pr":"9"}'
  _v2_rex core omp idle "$T/core" "$T/core" core
  local f l
  f="$(_v2_get "$(_v2_url 'fleet?ws=all')")"
  assert_eq "$(printf '%s' "$f" | jq -r '[.orchestrators[] | "\(.name)@\(.ws):\(.backend):\(.lane // "-"):\(.status)"] | sort | join(",")')" \
    "alpha-orch@alpha:herdr:-:working,bundle-orch@bundle:rex:-:idle,widget-ui@alpha:rex:ui:working"
  assert_eq "$(printf '%s' "$f" | jq -r '[.reviewers[] | "\(.name)@\(.ws):\(.backend):\(.repo)#\(.pr):\(.branch)"] | join(",")')" \
    "widget-pr-9-review@alpha:rex:widget#9:ABC-3-clash"
  # each keeps its own address: a Herdr pane id, or its Rex block
  assert_eq "$(printf '%s' "$f" | jq -r '[.orchestrators[] | select(.name == "alpha-orch" or .name == "bundle-orch") | .pane] | sort | join(" ")')" \
    "rex/session:bundle-orch/block:1 w0:p1"
  # the Agents screen's Attach: a Rex agent carries the run page's open command for its session and block, and its
  # session named; a Herdr agent keeps its pane for the dashboard's focus, and no command
  local h; h="$(_v2_home 'ws=all')" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '.agents[] | select(.name == "widget-ui") | [.open, .rex_session, .pane]')" \
    '[{"app":"Rex","command":"rex focus -s session:widget-ui block:1","target":"rex/session:widget-ui/block:1"},"session:widget-ui",null]' || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '.agents[] | select(.name == "alpha-orch") | [.open, .pane]')" '[null,"w0:p1"]' || { _v2_down; return 1; }
  # every workspace has its agents; core belongs to none
  assert_eq "$(printf '%s' "$f" | jq -r '[.orchestrators[].ws] | unique | join(",")')" "alpha,bundle"
  assert_eq "$(printf '%s' "$f" | jq '[.orchestrators[], .reviewers[] | select(.name == "core")] | length')" "0"
  # one workspace: only its own, whichever backend
  assert_eq "$(_v2_get "$(_v2_url 'fleet?ws=bundle')" | jq -r '[.orchestrators[].name] | join(",")')" "bundle-orch"
  # Today: the Rex lane is a row of its own, and every workspace is listed
  l="$(_v2_get "$(_v2_url 'lanes?ws=all')")"
  assert_eq "$(printf '%s' "$l" | jq -r '[.workspaces[] | .ws + ":" + ([.lanes[].agent] | join("+"))] | join(",")')" "alpha:widget-ui,bundle:"
  # a team member is live when a Rex agent of its alias runs
  jq -n '{feature: "feat", product: "widget", members: [{alias: "widget-ui", role: "builder", state: "working"}]}' > "$T/alpha/.cel/teams/feat/team.json"
  assert_eq "$(_v2_get "$(_v2_url 'teams?ws=alpha')" | jq -r '.items[0].members[0].live')" "working"
  # /api/state's agents of a workspace: in its directory, or a Rex agent
  # whose receipt names it (a reviewer stands in its review checkout)
  assert_eq "$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state" | jq -r '[.agents[] | "\(.name):\(.backend)"] | sort | join(",")')" \
    "alpha-orch:herdr,widget-pr-9-review:rex,widget-ui:rex"
  # focus is Herdr's: a Rex address never reaches herdr, a Herdr pane does
  local code
  code="$(curl -s -m 20 -o "$T/focus.out" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d '{"pane":"rex/session:widget-ui/block:1"}' "http://127.0.0.1:$DASH_PORT/api/focus")"
  assert_eq "$code" "400"
  assert_contains "$(cat "$T/focus.out")" "Rex"
  code="$(curl -s -m 20 -o "$T/focus.out" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d '{"pane":"w0:p1"}' "http://127.0.0.1:$DASH_PORT/api/focus")"
  assert_eq "$code" "200"
  assert_contains "$(cat "$T/herdr.argv")" "pane focus w0:p1"
  if grep -q 'rex/' "$T/herdr.argv"; then echo "a Rex address reached herdr"; _v2_down; return 1; fi
  _v2_down
}

# A box whose steward has not sampled yet: the feed says since when it is
# collecting, and carries the box's current CPU, memory and swap regardless.
test_v2_load_without_samples_says_collecting_and_has_current() {
  _v2_boot
  rm -f "$T/state/samples.jsonl"
  local l; l="$(_v2_get "$(_v2_url 'load?hours=24')")"
  assert_eq "$(printf '%s' "$l" | jq '.points | length')" "0"
  assert_eq "$(printf '%s' "$l" | jq '.collecting_since | type')" '"string"'
  assert_eq "$(printf '%s' "$l" | jq '(.current.load|type) == "number" and (.current.mem_pct|type) == "number" and (.current.swap_pct|type) == "number"')" "true"
  _v2_down
}

# Running services: the box's own (pages, the one dashboard) beside every
# workspace's declared services; no per-workspace dashboard rows, and the one
# dashboard is this server - up.
test_v2_services_lists_host_and_workspace_services() {
  _v2_boot
  printf 'name: bundle\ndash:\n  port: 1\nservices:\n  - name: gadget-preview\n    url: http://127.0.0.1:2\n' > "$T/bundle/workspace.yaml"
  local s; s="$(_v2_get "$(_v2_url 'services?ws=all')")"
  local names; names="$(printf '%s' "$s" | jq -r '[.items[] | .name + "@" + .ws] | join(",")')"
  assert_contains "$names" "pages@box"
  assert_contains "$names" "dashboard@box"
  assert_contains "$names" "gadget-preview@bundle"
  assert_eq "$(printf '%s' "$s" | jq -r '[.items[] | select(.name | startswith("dashboard "))] | length')" "0"
  assert_eq "$(printf '%s' "$s" | jq -r '.items[] | select(.name == "dashboard") | .state')" "up"
  s="$(_v2_get "$(_v2_url 'services?ws=bundle')")"
  assert_eq "$(printf '%s' "$s" | jq -r '[.items[] | select(.ws == "alpha")] | length')" "0"
  _v2_down
}

# Each service is probed on its own host (the box's servers bind the tailnet
# address, not loopback); the pages server on CEL_PAGES_HOST.
test_v2_services_probe_each_service_on_its_own_host() {
  _v2_boot
  local p2 lp
  python3 -c "import socket,sys,time;t=socket.socket();t.bind(('127.0.0.3',0));t.listen();open(sys.argv[1],'w').write(str(t.getsockname()[1]));time.sleep(60)" "$T/pages.port" &
  lp=$!
  p2="$(port_wait "$T/pages.port" "$lp")" || { kill "$lp" 2>/dev/null; _v2_down; return 1; }
  _dash_stop_group "$DASH_PID"
  CEL_PAGES_PORT="$p2" CEL_PAGES_HOST=127.0.0.3 _dash_launch "$T/dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\",\"slug\":\"alpha/widget\"}],\"services\":[]}" \
    "$T/bin:$PATH" || { kill "$lp" 2>/dev/null; _v2_down; return 1; }
  local s; s="$(_v2_get "$(_v2_url 'services?ws=all')")"
  kill "$lp" 2>/dev/null || true
  assert_eq "$(printf '%s' "$s" | jq -r '.items[] | select(.name == "pages") | .state')" "up"
  _v2_down
}

# Two simultaneous services requests share one `cel services` run.
test_v2_services_two_simultaneous_requests_run_cel_services_once() {
  _v2_boot
  : > "$T/cel.log"
  _v2_get "$(_v2_url 'services?ws=alpha')" > "$T/a.json" &
  local a=$!
  _v2_get "$(_v2_url 'services?ws=alpha')" > "$T/b.json" &
  wait "$a" $!
  assert_eq "$(grep -c '^services --workspace alpha' "$T/cel.log")" "1"
  assert_eq "$(jq -r '[.items[].name] | index("pages") != null' "$T/a.json")" "true"
  assert_eq "$(jq -r '[.items[].name] | index("pages") != null' "$T/b.json")" "true"
  _v2_down
}

# THE WARM-UP RUNS NO `cel services` (b167): its runs were kept 8 s, so a five-minute warm-up served nothing and cost
# a `cel services` per workspace in one minute. With Home open and the warm-up every second, none runs; asking the
# Services feed still runs it.
test_v2_the_warm_up_runs_no_cel_services_and_the_services_feed_still_does() {
  export CEL_DASH_WARM_MS=1000
  _v2_boot
  : > "$T/cel.log"
  local i
  for i in 1 2 3 4 5 6; do _v2_get "$(_v2_url 'home?ws=all')" >/dev/null || true; sleep 0.5; done
  assert_eq "$(grep -c '^services --workspace' "$T/cel.log")" "0" || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'services?ws=alpha')" >/dev/null
  assert_eq "$(grep -c '^services --workspace alpha' "$T/cel.log")" "1" || { _v2_down; return 1; }
  _v2_down
}

# --- the usage card's feed --------------------------------------------------
# One feed for the one card: subscriptions grouped by provider with every
# window projected to its reset, who runs on each account (omp's pool for the
# orchestrators, the gateway's vault for workers), and the pay-as-you-go
# balances with two workspaces on one key merged into one row.
_v2_quota_fixture() {
  local r2 r5
  r2="$(date -u -d "@$(( $(date +%s) + 172800 ))" +%Y-%m-%dT%H:%M:%SZ)"
  r5="$(date -u -d "@$(( $(date +%s) + 9000 ))" +%Y-%m-%dT%H:%M:%SZ)"
  jq -n --arg r2 "$r2" --arg r5 "$r5" '{
    subscriptions: [
      {provider: "claude", account: "ant-ana", label: "ana@alpha.test", source: "omp",
       windows: [{name: "5h", scope: null, used_pct: 6, resets_at: $r5},
                 {name: "7d", scope: null, used_pct: 80, resets_at: $r2},
                 {name: "7d", scope: "Fable", used_pct: 0, resets_at: $r2}]},
      {provider: "claude", account: "ant-ben", label: "ben@alpha.test", source: "omp",
       windows: [{name: "7d", scope: null, used_pct: 20, resets_at: $r2}]},
      {provider: "codex", account: "cx-ana", label: "ana@alpha.test", source: "omp",
       windows: [{name: "7d", scope: null, used_pct: 10, resets_at: $r2}]}],
    balances: [
      {provider: "openrouter", workspace: "alpha", remaining: "-0.11", state: "ok", floor: "2", unit: "usd", account: "aaaaaaaaaaaa", vetoed: true},
      {provider: "openrouter", workspace: "bundle", remaining: "-0.11", state: "ok", floor: "2", unit: "usd", account: "aaaaaaaaaaaa", vetoed: true},
      {provider: "deepseek", workspace: "alpha", remaining: "22.54", state: "ok", floor: "1", unit: "usd", account: "bbbbbbbbbbbb", vetoed: false}],
    orch_pool: {live: ["ana@alpha.test"], disabled: ["ben@alpha.test"]},
    gateway: ["claude|ana@alpha.test", "claude|ben@alpha.test"]}' > "$T/quota.json"
}

test_v2_usage_groups_by_provider_and_tags_who_runs_on_each_account() {
  _v2_boot; _v2_quota_fixture
  local u; u="$(_v2_get "$(_v2_url 'usage?ws=all')")"
  assert_eq "$(printf '%s' "$u" | jq -r '[.groups[].provider] | join(",")')" "claude,codex"
  assert_eq "$(printf '%s' "$u" | jq -r '.groups[0].accounts | length')" "2"
  assert_eq "$(printf '%s' "$u" | jq -r '.groups[0].accounts[] | select(.who == "ana@alpha.test") | .tags | join(",")')" "orch,workers"
  assert_eq "$(printf '%s' "$u" | jq -r '.groups[0].accounts[] | select(.who == "ben@alpha.test") | .tags | join(",")')" "workers,not orch"
  assert_eq "$(printf '%s' "$u" | jq -r '.summary.orch.serving, .summary.orch.of' | paste -sd/)" "1/2"
  # a scoped window is its own bar, labelled by its scope
  assert_contains "$(printf '%s' "$u" | jq -r '[.groups[0].accounts[0].windows[].label] | join(",")')" "Fable week"
  _v2_down
}

test_v2_usage_projects_each_window_and_flags_the_account_at_risk() {
  _v2_boot; _v2_quota_fixture
  local u; u="$(_v2_get "$(_v2_url usage)")"
  # 80% with 5 of 7 days gone is ~112% at reset
  assert_eq "$(printf '%s' "$u" | jq '.groups[0].accounts[0].windows[] | select(.label == "Week") | .projected_pct >= 100')" "true"
  assert_eq "$(printf '%s' "$u" | jq -r '[.summary.at_risk[].who] | join(",")')" "ana@alpha.test"
  assert_eq "$(printf '%s' "$u" | jq -r '.groups[0].accounts[0].windows[] | select(.label == "Week") | .level')" "warn"
  _v2_down
}

# A reading whose reset has passed is a window that is over - the card does
# not flag it, the same rule as the steward's quota_at_risk.
test_v2_usage_does_not_flag_a_window_whose_reset_has_passed() {
  _v2_boot; _v2_quota_fixture
  local past; past="$(date -u -d "@$(( $(date +%s) - 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  jq --arg p "$past" '.subscriptions[1].windows[0] |= (.used_pct = 97 | .resets_at = $p)' "$T/quota.json" > "$T/q.json" \
    && mv "$T/q.json" "$T/quota.json"
  local u; u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(printf '%s' "$u" | jq -r '[.summary.at_risk[].who] | join(",")')" "ana@alpha.test"
  assert_eq "$(printf '%s' "$u" | jq '.groups[0].accounts[] | select(.who == "ben@alpha.test") | .at_risk')" "false"
  _v2_down
}

# AH-261116: nor does it draw the old number. The card holds its last `cel
# quota` answer for a minute (longer while that read fails), so a reset can
# pass under it; that window - like one `cel quota` already marked reset - is
# drawn as reset with no number, no pace and no history point.
test_v2_usage_draws_a_window_whose_reset_passed_with_no_number() {
  _v2_boot; _v2_quota_fixture
  local past; past="$(date -u -d "@$(( $(date +%s) - 3600 ))" +%Y-%m-%dT%H:%M:%S.995970+00:00)"
  jq --arg p "$past" '.subscriptions[1].windows[0] |= (.used_pct = 97 | .resets_at = $p)
    | .subscriptions[2].windows[0] |= {name: "7d", scope: null, used_pct: null, resets_at: null, reset: true}' \
    "$T/quota.json" > "$T/q.json" && mv "$T/q.json" "$T/quota.json"
  local u; u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(printf '%s' "$u" | jq -c '.groups[0].accounts[] | select(.who == "ben@alpha.test") | .windows[0] | [.reset, .used_pct, .projected_pct, .level, .resets]')" \
    '[true,null,null,"ok",null]'
  assert_eq "$(printf '%s' "$u" | jq -c '.groups[1].accounts[0].windows[0] | [.reset, .used_pct, .projected_pct, .level]')" \
    '[true,null,null,"ok"]'
  assert_eq "$(printf '%s' "$u" | jq -r '[.summary.at_risk[].who] | join(",")')" "ana@alpha.test"
  _v2_down
}

# A RESET WITH NO ZONE IS UTC, as the shared rule reads it (sub_epoch in
# lib/quota.sh), whatever zone the dashboard runs in; epoch seconds are
# seconds. Read as local time at UTC+14, a reset three hours ahead was eleven
# hours gone, and the card drew a running window as reset. Both resets come
# from ONE clock read: two `date +%s` calls straddling a second boundary gave
# an epoch one second past the zoneless string it must equal (AH-261127).
test_v2_usage_reads_a_zoneless_reset_as_utc_like_the_shared_rule() {
  export TZ=Pacific/Kiritimati
  _v2_boot; _v2_quota_fixture
  local ahead secs
  secs="$(( $(date +%s) + 10800 ))"
  ahead="$(date -u -d "@$secs" +%Y-%m-%dT%H:%M:%S)"
  jq --arg z "$ahead" --argjson s "$secs" '.subscriptions[1].windows[0] |= (.used_pct = 30 | .resets_at = $z)
    | .subscriptions[2].windows[0] |= (.used_pct = 30 | .resets_at = $s)' \
    "$T/quota.json" > "$T/q.json" && mv "$T/q.json" "$T/quota.json"
  local u; u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(printf '%s' "$u" | jq -c '.groups[0].accounts[] | select(.who == "ben@alpha.test") | .windows[0] | [(.reset // false), .used_pct, .resets]')" \
    "[false,30,\"${ahead}.000Z\"]"
  assert_eq "$(printf '%s' "$u" | jq -c '.groups[1].accounts[0].windows[0] | [(.reset // false), .used_pct, .resets]')" \
    "[false,30,\"${ahead}.000Z\"]"
  _v2_down
}

# A LAST-KNOWN WINDOW - the read failed, its window still running - keeps its
# number, says when it was read, and still counts: a spent week is at risk.
test_v2_usage_keeps_a_last_known_window_and_says_so() {
  _v2_boot; _v2_quota_fixture
  local read; read="$(date -u -d "@$(( $(date +%s) - 600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  jq --arg r "$read" '.subscriptions[1].windows[0] |= (.used_pct = 100 | .stale = true | .read_at = $r)' \
    "$T/quota.json" > "$T/q.json" && mv "$T/q.json" "$T/quota.json"
  local u; u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(printf '%s' "$u" | jq -c '.groups[0].accounts[] | select(.who == "ben@alpha.test") | .windows[0] | [.last_known, .read_at, .used_pct, .at_risk]')" \
    "[true,\"${read%Z}.000Z\",100,true]"
  assert_eq "$(printf '%s' "$u" | jq -r '[.summary.at_risk[].who] | join(",")')" "ana@alpha.test,ben@alpha.test"
  _v2_down
}

# AN UNREAD ONE IS NOT A PACE (AH-261118). Hours without a read, `cel quota`
# marks the window `unread`: still drawn with its last number, never
# projected, and at risk only when spent - the same rule as the steward's
# quota_at_risk.
_v2_unread_fixture() { # <used-pct>
  local read; read="$(date -u -d "@$(( $(date +%s) - 3 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  jq --arg r "$read" --argjson u "$1" '.subscriptions[1].windows[0] |= (.used_pct = $u | .stale = true | .read_at = $r | .unread = true)' \
    "$T/quota.json" > "$T/q.json" && mv "$T/q.json" "$T/quota.json"
}
test_v2_usage_does_not_flag_an_unread_last_known_window() {
  _v2_boot; _v2_quota_fixture; _v2_unread_fixture 97
  local u; u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(printf '%s' "$u" | jq -c '.groups[0].accounts[] | select(.who == "ben@alpha.test") | .windows[0] | [.last_known, .unread, .used_pct, .projected_pct, .at_risk]')" \
    "[true,true,97,97,false]"
  assert_eq "$(printf '%s' "$u" | jq -r '[.summary.at_risk[].who] | join(",")')" "ana@alpha.test"
  _v2_down
}

# A SPENT ONE STAYS SPENT: unread at 100% is still at risk.
test_v2_usage_keeps_an_unread_spent_window_at_risk() {
  _v2_boot; _v2_quota_fixture; _v2_unread_fixture 100
  local u; u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(printf '%s' "$u" | jq -c '.groups[0].accounts[] | select(.who == "ben@alpha.test") | .windows[0] | [.unread, .used_pct, .projected_pct, .at_risk]')" \
    "[true,100,100,true]"
  assert_eq "$(printf '%s' "$u" | jq -r '[.summary.at_risk[].who] | join(",")')" "ana@alpha.test,ben@alpha.test"
  _v2_down
}

# Spent on the RAW reading, as quota_at_risk: 99.6% draws as 100 but is not
# spent, so unread it is not at risk.
test_v2_usage_unread_spent_is_judged_on_the_raw_percentage() {
  _v2_boot; _v2_quota_fixture; _v2_unread_fixture 99.6
  local u; u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(printf '%s' "$u" | jq -c '.groups[0].accounts[] | select(.who == "ben@alpha.test") | .windows[0] | [.unread, .used_pct, .at_risk]')" \
    "[true,100,false]"
  assert_eq "$(printf '%s' "$u" | jq -r '[.summary.at_risk[].who] | join(",")')" "ana@alpha.test"
  _v2_down
}

# THE CARD SAYS HOW OLD ITS READING IS AND WHETHER A READ IS RUNNING. `cel quota
# --json` answers with the time of the reading it drew from (lib/quota.sh); the
# usage feed and the home feed carry that answer as it stands.
test_v2_usage_carries_the_reading_time_and_whether_a_read_is_running() {
  _v2_boot; _v2_quota_fixture
  jq '. + {reading: {at: "2026-12-11T10:00:00Z", age_s: 70, refreshing: true, failed: null}}' "$T/quota.json" > "$T/q.json" && mv "$T/q.json" "$T/quota.json"
  local u h
  u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(printf '%s' "$u" | jq -c '.reading')" '{"at":"2026-12-11T10:00:00Z","age_s":70,"refreshing":true,"failed":null}'
  h="$(_v2_get "$(_v2_url 'home?ws=all')")"
  assert_eq "$(printf '%s' "$h" | jq -r '.usage.reading.refreshing')" true
  _v2_down
}

test_v2_usage_merges_a_shared_balance_and_counts_below_floor() {
  _v2_boot; _v2_quota_fixture
  local u; u="$(_v2_get "$(_v2_url 'usage?ws=all')")"
  assert_eq "$(printf '%s' "$u" | jq -r '.balances[] | select(.provider == "openrouter") | .workspaces | join(",")')" "alpha,bundle"
  assert_eq "$(printf '%s' "$u" | jq '.balances | length')" "2"
  assert_eq "$(printf '%s' "$u" | jq '.summary.below_floor')" "1"
  assert_eq "$(printf '%s' "$u" | jq '.summary.funded')" "22.54"
  # the filter narrows balances; subscriptions are the box's and always shown
  u="$(_v2_get "$(_v2_url 'usage?ws=bundle')")"
  assert_eq "$(printf '%s' "$u" | jq -r '[.balances[].provider] | join(",")')" "openrouter"
  assert_eq "$(printf '%s' "$u" | jq '.groups | length')" "2"
  _v2_down
}

# The snapshot once the build behind a cold start has landed: neither stale
# nor still loading (prints it; fails after ~30 s)
_v2_snap_built() { # <ws>
  local s i
  for i in $(seq 1 60); do
    s="$(_v2_get "$(_v2_url "snapshot?ws=$1")")" || return 1
    if printf '%s' "$s" | jq -e '(.stale // false) == false and (.loading // []) == []' >/dev/null; then printf '%s' "$s"; return 0; fi
    sleep 0.5
  done
  echo "the snapshot never finished building" >&2; return 1
}
_v2_secs_under() { awk -v t="$1" -v max="$2" 'BEGIN { exit !(t < max) }'; }

# A refresh paints from one snapshot of every card's feed, and a
# feed answered from the warm cache says when it was computed
test_v2_snapshot_carries_every_card_feed_with_its_age() {
  _v2_boot
  local s; s="$(_v2_snap_built all)" || { _v2_down; return 1; }
  local f
  for f in fleet services since activity stuck lanes load merges cycle heat usage teams; do
    assert_eq "$(printf '%s' "$s" | jq --arg f "$f" '.feeds[$f].v != null')" "true"
    assert_eq "$(printf '%s' "$s" | jq --arg f "$f" '.feeds[$f].at | test("^[0-9]{4}-")')" "true"
  done
  # the snapshot is what the feed itself answers, shape for shape
  assert_eq "$(printf '%s' "$s" | jq '.feeds.merges.v.days | length')" "14"
  local h; h="$(curl -sf -m 20 -D - -o /dev/null "$(_v2_url 'heat?ws=all')" | tr -d '\r' | grep -i '^x-cel-computed-at:' || true)"
  assert_contains "$h" "x-cel-computed-at"
  _v2_down
}

# THE FIRST LOAD AFTER A RESTART NEVER WAITS ON THE SLOW FEEDS. With every gh
# call taking 4 s, a cold start answers the snapshot and /api/state at once
# from what was saved before the restart - marked stale, with its age - while
# the build runs behind it; once that lands, the live answer replaces it and
# is saved in its place, private. After that the file is never served again:
# what an act changed is read live.
test_v2_cold_start_serves_the_saved_snapshot_at_once_marked_stale() {
  _v2_boot
  sed -i 's|^esac$|esac; sleep 4|' "$T/bin/gh"
  local at d="$T/state/dash-saved"; at="$(_v2_ago 7200)"
  mkdir -p "$d"
  jq -n --arg at "$at" '{at: $at, v: {at: $at, feeds: {merges: {v: {marker: "saved-before-restart"}, at: $at}}}}' > "$d/snapshot.all.json"
  jq -n --arg at "$at" '{at: $at, v: {workspace: "alpha", needsYou: [], marker: "saved-state"}}' > "$d/state.alpha.json"
  local t s
  t="$(curl -sf -m 20 -o "$T/snap" -w '%{time_total}' "$(_v2_url 'snapshot?ws=all')")" || { _v2_down; return 1; }
  _v2_secs_under "$t" 2 || { echo "cold snapshot took ${t}s"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.stale, .as_of, .feeds.merges.v.marker]' "$T/snap")" "[true,\"$at\",\"saved-before-restart\"]" || { _v2_down; return 1; }
  t="$(curl -sf -m 20 -D "$T/st.h" -o "$T/st.json" -w '%{time_total}' "http://127.0.0.1:$DASH_PORT/api/state")" || { _v2_down; return 1; }
  _v2_secs_under "$t" 2 || { echo "cold /api/state took ${t}s"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, .as_of, .marker]' "$T/st.json")" "[true,\"$at\",\"saved-state\"]" || { _v2_down; return 1; }
  assert_contains "$(tr -d '\r' < "$T/st.h" | grep -i '^x-cel-computed-at:')" "${at%Z}" || { _v2_down; return 1; }
  # the next ask waits for the live read the first one started
  assert_eq "$(_v2_get "http://127.0.0.1:$DASH_PORT/api/state" | jq -c '[.saved, .as_of, .marker, (.needsYou | type)]')" '[null,null,null,"array"]' || { _v2_down; return 1; }
  sed -i 's|; sleep 4$||' "$T/bin/gh"
  s="$(_v2_snap_built all)" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$s" | jq -c '[.as_of, .feeds.merges.v.marker, (.feeds.merges.v.days | length)]')" '[null,null,14]' || { _v2_down; return 1; }
  # the build replaced what was saved, privately
  assert_eq "$(jq -c --arg at "$at" '[(.v.feeds.merges.v.days | length), (.v.stale // false), (.at > $at)]' "$d/snapshot.all.json")" '[14,false,true]' || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.v.marker, .v.workspace]' "$d/state.alpha.json")" '[null,"alpha"]' || { _v2_down; return 1; }
  assert_eq "$(stat -c '%a' "$d" "$d/snapshot.all.json" "$d/state.alpha.json" | paste -sd' ' -)" "700 600 600" || { _v2_down; return 1; }
  # served once, at the cold start: an act forgets the answers, and they are
  # read again live, never from the file
  jq -n --arg at "$at" '{at: $at, v: {at: $at, feeds: {}}}' > "$d/snapshot.all.json"
  jq -n --arg at "$at" '{at: $at, v: {workspace: "alpha", marker: "saved-state"}}' > "$d/state.alpha.json"
  curl -s -m 20 -o /dev/null -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" -d '{"event":"test"}' "http://127.0.0.1:$DASH_PORT/api/client-log"
  assert_eq "$(_v2_get "http://127.0.0.1:$DASH_PORT/api/state" | jq -c '[.saved, .marker]')" '[null,null]' || { _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'snapshot?ws=all')" | jq -c '[.stale, (.feeds | length)]')" '[null,12]' || { _v2_down; return 1; }
  _v2_down
}

# With nothing saved (a first start), a cold start still does not wait on
# gh: the snapshot carries the roster (who is running, its PR list still
# loading) and the feeds that need no gh, and names the rest `loading`;
# /api/state carries decisions, inbox and agents, and names its slow parts.
test_v2_cold_start_with_nothing_saved_answers_the_fast_feeds_and_marks_slow_loading() {
  CEL_DASH_SNAPSHOT_FAST_MS=15000 _v2_boot
  sed -i 's|^esac$|esac; sleep 8|' "$T/bin/gh"
  local t
  t="$(curl -sf -m 30 -o "$T/snap" -w '%{time_total}' "$(_v2_url 'snapshot?ws=all')")" || { _v2_down; return 1; }
  _v2_secs_under "$t" 6 || { echo "cold snapshot took ${t}s"; _v2_down; return 1; }
  assert_eq "$(jq -c '(.stale // false), ([.loading[] | select(IN("since", "activity", "stuck", "lanes", "merges", "cycle", "heat"))] | length)' "$T/snap" | paste -sd' ' -)" "false 7" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.feeds.fleet.v.loading, (.feeds.fleet.v.orchestrators | type), (.feeds.fleet.v.prs | length)]' "$T/snap")" '[["prs"],"array",0]' || { _v2_down; return 1; }
  assert_eq "$(jq -c '[(.feeds.load.v | type), (.feeds.teams.v.items | type), (.feeds.services.v.items | type)]' "$T/snap")" '["object","array","array"]' || { _v2_down; return 1; }
  t="$(curl -sf -m 30 -o "$T/st.json" -w '%{time_total}' "http://127.0.0.1:$DASH_PORT/api/state")" || { _v2_down; return 1; }
  _v2_secs_under "$t" 6 || { echo "cold /api/state took ${t}s"; _v2_down; return 1; }
  assert_eq "$(jq -c '[(.loading | index("prs") != null), (.needsYou | type), (.inbox | length > 0), (.agents | type), (.saved // false)]' "$T/st.json")" '[true,"array",true,"array",false]' || { _v2_down; return 1; }
  # and the build fills them in (gh answering at once again, so it does not
  # wait out every slow call)
  sed -i 's|; sleep 8$||' "$T/bin/gh"
  assert_eq "$(_v2_snap_built all | jq -c '[(.feeds.fleet.v.prs | length), (.feeds.fleet.v.loading // null)]')" '[2,null]' || { _v2_down; return 1; }
  _v2_down
}

# "Since you last looked" is per browser - its own seen-cookie - so it is
# never saved for a restart, nor replayed from a file that has one: a stale
# answer says it is loading, and once live each browser gets its own. And a
# saved snapshot is served only for a workspace the registry still names.
test_v2_saved_snapshot_never_replays_since_or_a_removed_workspace() {
  _v2_boot
  local at d="$T/state/dash-saved" A='cel_v2_seen=aaaaaaaaaaaaaaaaaaaaaaaa' B='cel_v2_seen=bbbbbbbbbbbbbbbbbbbbbbbb'; at="$(_v2_ago 7200)"
  mkdir -p "$d"
  for f in all bundle gone; do
    jq -n --arg at "$at" '{at: $at, v: {at: $at, feeds: {merges: {v: {marker: "saved"}, at: $at}, since: {v: {at: $at, marker: "browser-a"}, at: $at}}}}' > "$d/snapshot.$f.json"
  done
  local s; s="$(_v2_get -H "cookie: $B" "$(_v2_url 'snapshot?ws=all')")" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$s" | jq -c '[.stale, .feeds.merges.v.marker, (.feeds | has("since")), .loading]')" '[true,"saved",false,["since"]]' || { _v2_down; return 1; }
  # a registered workspace's file is served; a removed one's is not - its
  # filter is unknown, as it always was
  assert_eq "$(_v2_get "$(_v2_url 'snapshot?ws=bundle')" | jq -c '[.stale, .feeds.merges.v.marker]')" '[true,"saved"]' || { _v2_down; return 1; }
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "$(_v2_url 'snapshot?ws=gone')")" "400" || { _v2_down; return 1; }
  # browser A has looked; browser B never has: live, each gets its own
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -X POST -H "cookie: $A" -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" "$(_v2_url seen)")" "200" || { _v2_down; return 1; }
  _v2_snap_built all >/dev/null || { _v2_down; return 1; }
  assert_eq "$(jq '.v.feeds | has("since")' "$d/snapshot.all.json")" "false" || { _v2_down; return 1; }
  local sa sb
  sa="$(_v2_get -H "cookie: $A" "$(_v2_url 'snapshot?ws=all')" | jq -r .feeds.since.v.at)"
  sb="$(_v2_get -H "cookie: $B" "$(_v2_url 'snapshot?ws=all')" | jq -r .feeds.since.v.at)"
  assert_eq "$(jq -r --arg a "$sa" '.aaaaaaaaaaaaaaaaaaaaaaaa == $a' "$T/state/dash-seen.json")" "true" || { _v2_down; return 1; }
  [ "$sa" != "$sb" ] || { echo "both browsers got since=$sa"; _v2_down; return 1; }
  _v2_down
}

# A build made while an upstream failed is served (degraded, as always) but
# never saved: the last good answer on disk stands for the next restart.
test_v2_failed_build_keeps_the_last_good_saved_snapshot() {
  _v2_boot_failing_gh
  local at d="$T/state/dash-saved"; at="$(_v2_ago 7200)"
  mkdir -p "$d"
  jq -n --arg at "$at" '{at: $at, v: {at: $at, feeds: {merges: {v: {marker: "last-good"}, at: $at}}}}' > "$d/snapshot.all.json"
  jq -n --arg at "$at" '{at: $at, v: {workspace: "alpha", marker: "last-good"}}' > "$d/state.alpha.json"
  local before; before="$(cat "$d/snapshot.all.json" "$d/state.alpha.json" | sha256sum)"
  assert_eq "$(_v2_get "$(_v2_url 'snapshot?ws=all')" | jq -c '[.stale, .feeds.merges.v.marker]')" '[true,"last-good"]' || { _v2_down; return 1; }
  assert_eq "$(_v2_get "http://127.0.0.1:$DASH_PORT/api/state" | jq -r .marker)" "last-good" || { _v2_down; return 1; }
  # the builds land - gh failed under them - and are what the page now gets
  _v2_snap_built all >/dev/null || { _v2_down; return 1; }
  assert_eq "$(_v2_get "http://127.0.0.1:$DASH_PORT/api/state" | jq -c '[.saved, .marker]')" '[null,null]' || { _v2_down; return 1; }
  sleep 1
  assert_eq "$(cat "$d/snapshot.all.json" "$d/state.alpha.json" | sha256sum)" "$before" || { _v2_down; return 1; }
  assert_eq "$(find "$d" -name '*.tmp' | wc -l)" "0"
  _v2_down
}

# --- Feature teams ------------------------------------------------------------
# The card's feed reads each workspace's .cel/teams/<feature>/ - team.json,
# events.jsonl, verdicts.json - and nothing else: the candidate is the latest
# candidate.updated event (a member's recorded branch is never read as one),
# live is an agent of exactly the member's alias, and a team.json that does
# not parse is a row saying so.
_V2_H1=1111111111111111111111111111111111111111
_V2_H2=2222222222222222222222222222222222222222
_v2_team_fixture() {
  local d="$T/alpha/.cel/teams/checkout-v2" g="$T/alpha/.cel/teams/gadget-api"
  mkdir -p "$d" "$g" "$T/alpha/.cel/teams/broken" "$T/alpha/.cel/teams/no-roster-yet" "$g/wt/alpha-gadget-api-builder"
  jq -n --arg c "$(_v2_ago 1200)" '{feature: "checkout-v2", product: "widget", workspace: "alpha", lead: "widget-orch", repos: ["widget"],
    created: $c, state: "open", members: [
      {alias: "widget-checkout-v2-builder", role: "builder", focus: "frontend", repo: "widget", branch: "team/checkout-v2/builder", state: "working", created: $c},
      {alias: "widget-checkout-v2-qa", role: "qa", focus: "browser", repo: null, state: "reserved", created: $c},
      {alias: "widget-checkout-v2-design", role: "design", focus: "ux", state: "retired", created: $c}]}' > "$d/team.json"
  {
    jq -nc --arg t "$(_v2_ago 1200)" '{ts: $t, by: "widget-orch", type: "member.reserved", data: {alias: "widget-checkout-v2-qa"}}'
    jq -nc --arg t "$(_v2_ago 3000)" --arg h "$_V2_H1" '{ts: $t, by: "widget-orch", type: "candidate.updated", data: {repo: "widget", head: $h}}'
    printf '{"torn line\n'
    jq -nc --arg t "$(_v2_ago 100)" --arg h "$_V2_H2" '{ts: $t, by: "widget-orch", type: "candidate.updated", data: {repo: "widget", head: $h}}'
  } > "$d/events.jsonl"
  jq -n --arg h1 "$_V2_H1" --arg h2 "$_V2_H2" --arg a "$(_v2_ago 2000)" --arg b "$(_v2_ago 50)" '[
    {role: "qa", focus: "browser", repo: "widget", head: $h1, verdict: "pass", by: "widget-checkout-v2-qa", at: $a, evidence: []},
    {role: "reviewer", focus: "security", repo: "widget", head: $h1, verdict: "pass", by: "widget-pr-7-review", at: $a, evidence: []},
    {role: "reviewer", focus: "security", repo: "widget", head: $h2, verdict: "changes", by: "widget-pr-7-review", at: $b, evidence: []}]' > "$d/verdicts.json"
  # a builder with a branch and a checkout on disk, and no candidate recorded:
  # nothing on disk is promoted to a candidate
  jq -n --arg c "$(_v2_ago 600)" --arg wt "$g/wt/alpha-gadget-api-builder" '{feature: "gadget-api", product: "widget", lead: "widget-orch",
    repos: ["widget"], created: $c, state: "open", members: [{alias: "alpha-gadget-api-builder", role: "builder", focus: "backend",
    repo: "widget", branch: "team/gadget-api/builder", worktree: $wt, state: "ready", created: $c}]}' > "$g/team.json"
  printf 'gitdir: /nowhere\n' > "$g/wt/alpha-gadget-api-builder/.git"
  printf '{"feature": "broken", "members": [' > "$T/alpha/.cel/teams/broken/team.json"
  printf '#!/usr/bin/env bash\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-checkout-v2-builder\",\"agent\":\"pi\",\"agent_status\":\"working\",\"cwd\":\"$d\",\"pane_id\":\"w5:p1\"}],\"workspaces\":[]}}'" > "$T/bin/herdr"
}

test_v2_teams_feed_reads_the_team_files_only() {
  _v2_boot; _v2_team_fixture
  local f; f="$(_v2_get "$(_v2_url 'teams?ws=alpha')")"
  assert_eq "$(printf '%s' "$f" | jq -r '[.items[].feature] | join(",")')" "broken,checkout-v2,gadget-api"
  assert_eq "$(printf '%s' "$f" | jq -r '.items[0].error')" "team.json does not parse"
  local t; t="$(printf '%s' "$f" | jq -c '.items[1]')"
  assert_eq "$(printf '%s' "$t" | jq -r '"\(.product)|\(.lead)|\(.state)"')" "widget|widget-orch|open"
  assert_eq "$(printf '%s' "$t" | jq -r '[.members[] | "\(.alias)|\(.role)/\(.focus)|\(.state)|\(.live)"] | join(",")')" \
    "widget-checkout-v2-builder|builder/frontend|working|working,widget-checkout-v2-qa|qa/browser|reserved|not running,widget-checkout-v2-design|design/ux|retired|not running"
  assert_eq "$(printf '%s' "$t" | jq -r '[.candidates[] | "\(.repo)@\(.head)"] | join(",")')" "widget@$_V2_H2"
  # each role's latest word; qa's is for the old head, the reviewer's for the candidate
  assert_eq "$(printf '%s' "$t" | jq -r '[.verdicts[] | "\(.role)/\(.focus) \(.verdict) \(.head[0:4]) \(.fresh)"] | sort | join(",")')" \
    "qa/browser pass 1111 stale,reviewer/security changes 2222 fresh"
  assert_eq "$(printf '%s' "$t" | jq -r '[.owes[] | "\(.who): \(.what)"] | join(" | ")')" \
    "widget-orch: widget-checkout-v2-qa reserved 20m ago - launch unconfirmed: look, then retire it or add it again | widget-orch: widget@222222222222: reviewer/security says changes"
  t="$(printf '%s' "$f" | jq -c '.items[2]')"
  assert_eq "$(printf '%s' "$t" | jq -c '.candidates')" "[]"
  assert_eq "$(printf '%s' "$t" | jq -r '.owes[0].who')" "alpha-gadget-api-builder"
  # another workspace's view has none of alpha's teams
  assert_eq "$(_v2_get "$(_v2_url 'teams?ws=bundle')" | jq -c '.items')" "[]"
  _v2_down
}

# a second request for a computed feed is served from the cache - the inbox
# is not re-parsed per request - yet a new inbox line still shows up
test_v2_feed_cache_serves_warm_and_sees_new_mail() {
  _v2_boot
  _v2_get "$(_v2_url 'activity?limit=50')" >/dev/null
  printf '{"id":"1000000000000000009","ts":"%s","to":"root","from":"steward","kind":"blocked","message":"gadget wedged"}\n' "$(_v2_ago 10)" >> "$T/inbox/alpha.jsonl"
  local i a=""; for i in $(seq 1 20); do
    a="$(_v2_get "$(_v2_url 'activity?limit=50')")"
    printf '%s' "$a" | grep -q 'gadget wedged' && break; sleep 0.3
  done
  assert_contains "$a" "gadget wedged"
  _v2_down
}

# The Needs-you card comes from /api/state, which must be
# warm like the feeds, and before its first answer the page says loading -
# never a count of 0 that reads as "nothing needs you". (A cold start's first
# answer is its own - see test_v2_cold_start_*; warm means every ask after.)
test_v2_state_is_served_warm_and_needs_you_never_paints_zero_before_data() {
  _v2_boot
  curl -sf -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/state"
  local a b
  a="$(curl -sf -m 20 -D - -o /dev/null "http://127.0.0.1:$DASH_PORT/api/state" | tr -d '\r' | grep -i '^x-cel-computed-at:' || true)"
  b="$(curl -sf -m 20 -D - -o /dev/null "http://127.0.0.1:$DASH_PORT/api/state" | tr -d '\r' | grep -i '^x-cel-computed-at:' || true)"
  assert_contains "$a" "x-cel-computed-at"
  assert_eq "$b" "$a"
  local html; html="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/classic")"
  assert_eq "$(printf '%s' "$html" | grep -c 'id="nyc">0<' || true)" "0"
  _v2_down
}

# /api/state asks racing inbox appends all answer 200, and the last answer
# shows the last line.
test_v2_state_asks_racing_inbox_changes_never_fail() {
  _v2_boot
  curl -sf -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/state"
  local i pids=()
  for i in 1 2 3 4 5 6; do
    printf '{"id":"100000000000000010%s","ts":"%s","to":"root","from":"steward","kind":"status","message":"widget %s"}\n' "$i" "$(_v2_ago 5)" "$i" >> "$T/inbox/alpha.jsonl"
    curl -s -m 20 -o /dev/null -w '%{http_code}\n' "http://127.0.0.1:$DASH_PORT/api/state" >> "$T/codes" & pids+=($!)
    sleep 0.05
  done
  wait "${pids[@]}"
  assert_eq "$(sort -u "$T/codes" | tr -d '\n')" "200"
  assert_contains "$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state")" "widget 6"
  _v2_down
}

# The merged-PR list is fetched by date, not by count, so a busy repo's oldest
# merges are never dropped.
_v2_gh_merges() { # <count>: a gh that answers <count> merges only to a dated search, 200 otherwise
  local m; m="$(_v2_ago 7200)"
  cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/gh.log"
case "\$*" in *--state\ merged*) ;; *) printf '[]'; exit 0 ;; esac
n=$1; case "\$*" in *merged:\>=*) ;; *) n=200 ;; esac
printf '['; for i in \$(seq 1 \$n); do [ \$i -gt 1 ] && printf ','; printf '{"number":%d,"title":"t","url":"u","headRefName":"b","createdAt":"$m","mergedAt":"$m"}' \$i; done; printf ']'
EOF
  chmod +x "$T/bin/gh"
}
test_v2_merges_counts_a_busy_repo_in_full() {
  _v2_boot
  _v2_gh_merges 250
  sleep 1; : > "$T/gh.log"; kill -USR2 "$DASH_PID"; sleep 0.3
  assert_eq "$(_v2_get "$(_v2_url 'merges?days=14')" | jq '[.days[].counts.widget // 0] | add')" "250"
  assert_contains "$(cat "$T/gh.log")" "merged:>="
  _v2_down
}

# The day boundary is the box's local midnight, in every feed.
test_v2_merges_buckets_by_local_midnight() {
  local tz=Pacific/Auckland y d2 a b
  y="$(TZ=$tz date -d 'yesterday' +%F)"; d2="$(TZ=$tz date -d '2 days ago' +%F)"
  a="$(date -u -d "TZ=\"$tz\" $y 00:30" +%Y-%m-%dT%H:%M:%SZ)"; b="$(date -u -d "TZ=\"$tz\" $d2 23:30" +%Y-%m-%dT%H:%M:%SZ)"
  TZ=$tz _v2_boot
  printf '#!/usr/bin/env bash\ncase "$*" in *--state\\ merged*) printf %%s %s ;; *) printf %%s "[]" ;; esac\n' \
    "'[{\"number\":1,\"title\":\"a\",\"url\":\"u\",\"headRefName\":\"x\",\"createdAt\":\"$b\",\"mergedAt\":\"$a\"},{\"number\":2,\"title\":\"b\",\"url\":\"u\",\"headRefName\":\"y\",\"createdAt\":\"$b\",\"mergedAt\":\"$b\"}]'" > "$T/bin/gh"
  sleep 1; kill -USR2 "$DASH_PID"; sleep 0.3
  local m; m="$(_v2_get "$(_v2_url 'merges?days=14')")"
  assert_eq "$(printf '%s' "$m" | jq --arg d "$y" '.days[] | select(.day==$d) | .counts.widget')" "1"
  assert_eq "$(printf '%s' "$m" | jq --arg d "$d2" '.days[] | select(.day==$d) | .counts.widget')" "1"
  assert_eq "$(printf '%s' "$m" | jq -r '.timezone')" "$tz"
  _v2_down
}

# A repo the box cannot read is flagged, not counted as 0 merges.
# GitHub's search answers an unreadable repo with an empty list and exit 0, so
# "no merges" has to be checked against the repo itself.
test_v2_merges_flags_an_unreadable_repo() {
  _v2_boot
  cat >"$T/bin/gh" <<'EOF2'
#!/usr/bin/env bash
case "$*" in
  *--search*) printf '[]' ;;
  *) echo "GraphQL: Could not resolve to a Repository with the name 'alpha/widget'. (repository)" >&2; exit 1 ;;
esac
EOF2
  sleep 1; kill -USR2 "$DASH_PID"; sleep 0.3
  assert_eq "$(_v2_get "$(_v2_url 'merges?days=14')" | jq -c '.no_access')" '["widget"]'
  _v2_down
}

# A rate limit or a network blip is not "no access".
test_v2_merges_does_not_call_a_transient_failure_no_access() {
  _v2_boot
  printf '#!/usr/bin/env bash\necho "API rate limit exceeded" >&2\nexit 1\n' > "$T/bin/gh"
  sleep 1; kill -USR2 "$DASH_PID"; sleep 0.3
  local m; m="$(_v2_get "$(_v2_url 'merges?days=14')")"
  assert_eq "$(printf '%s' "$m" | jq -c '.no_access')" '[]'
  assert_eq "$(printf '%s' "$m" | jq -c '.unavailable')" '["widget"]'
  _v2_down
}

# One long ask fetches its own window; it does not widen the shared fetch
# every card uses.
test_v2_a_long_window_ask_does_not_widen_the_shared_fetch() {
  _v2_boot
  sleep 1; : > "$T/gh.log"; kill -USR2 "$DASH_PID"; sleep 0.3
  _v2_get "$(_v2_url 'heat?days=365')" >/dev/null
  _v2_get "$(_v2_url 'merges?days=14')" >/dev/null
  local d365 d90
  d365="$(date -u -d '365 days ago' +%F)"; d90="$(date -u -d '90 days ago' +%F)"
  assert_contains "$(cat "$T/gh.log")" "merged:>=$d365"
  assert_contains "$(cat "$T/gh.log")" "merged:>=$d90"
  : > "$T/gh.log"; kill -USR2 "$DASH_PID"; sleep 0.3
  _v2_get "$(_v2_url 'merges?days=14')" >/dev/null
  assert_eq "$(grep -c -- "merged:>=$d365" "$T/gh.log")" "0"
  _v2_down
}

# ---- the drive routes behind an orchestrator's room ------------------------
# A live orchestrator (alpha-orch) whose session file is a fixture: herdr is
# re-stubbed to name it, so `cel agent` (the real one) resolves it.
_v2_drive_fixture() {
  mkdir -p "$T/sess"
  SESS="$T/sess/alpha-orch.jsonl"
  cat >"$T/bin/herdr" <<EOF2
#!/usr/bin/env bash
case "\$*" in
  "agent list") printf '%s\n' '{"result":{"agents":[{"name":"alpha-orch","agent":"omp","agent_status":"working","cwd":"$T/alpha","pane_id":"w1:p9","agent_session":{"kind":"path","value":"$SESS"}}]}}' ;;
  "pane list") printf '%s\n' '{"result":{"panes":[]}}' ;;
  *) printf '%s\n' '{"result":{"agents":[],"workspaces":[],"panes":[]}}' ;;
esac
EOF2
  chmod +x "$T/bin/herdr"
  # a credential-shaped string, assembled here so no literal is ever committed
  FAKE_SECRET="sk-$(printf 'q%.0s' $(seq 1 24))"
  {
    printf '{"type":"session","id":"s0"}\n'
    printf '{"type":"message","id":"e1","parentId":null,"timestamp":"2026-01-01T10:00:00Z","message":{"role":"user","content":"hello widget"}}\n'
    printf '{"type":"message","id":"e2","parentId":"e1","timestamp":"2026-01-01T10:00:05Z","message":{"role":"assistant","model":"gadget-1","content":[{"type":"text","text":"key is %s"},{"type":"toolCall","id":"c1","name":"bash","arguments":{"command":"ls"}}]}}\n' "$FAKE_SECRET"
  } > "$SESS"
}

test_v2_drive_list_and_tail_are_incremental_no_store_and_redacted() {
  _v2_boot; _v2_drive_fixture
  assert_eq "$(_v2_get "$(_v2_url drive/list)" | jq -r '.[0].name')" "alpha-orch"
  curl -s -m 20 -D "$T/h1" -o "$T/t1" "$(_v2_url 'drive/tail?orch=alpha-orch')"
  assert_contains "$(tr -d '\r' < "$T/h1")" "cache-control: no-store"
  assert_eq "$(jq -r '[.events[].kind] | join(",")' "$T/t1")" "user,assistant,tool"
  if grep -q "$FAKE_SECRET" "$T/t1"; then echo "secret leaked into the tail"; return 1; fi
  assert_eq "$(jq -r .last "$T/t1")" "e2"
  assert_eq "$(jq -r .status "$T/t1")" "working"
  assert_eq "$(jq -r .model "$T/t1")" "gadget-1"
  printf '{"type":"message","id":"e3","parentId":"e2","timestamp":"2026-01-01T10:01:00Z","message":{"role":"assistant","content":[{"type":"text","text":"done with beta"}]}}\n' >> "$SESS"
  local t2; t2="$(_v2_get "$(_v2_url 'drive/tail?orch=alpha-orch&since=e2')")"
  assert_eq "$(printf '%s' "$t2" | jq -r '[.events[].text] | join("|")')" "done with beta"
  assert_eq "$(printf '%s' "$t2" | jq -r .reset)" "false"
  # nothing new: nothing sent
  assert_eq "$(_v2_get "$(_v2_url 'drive/tail?orch=alpha-orch&since=e3')" | jq '.events | length')" "0"
  assert_eq "$(curl -s -o /dev/null -w '%{http_code}' "$(_v2_url 'drive/tail?orch=nobody-orch')")" "404"
  _v2_down
}

test_v2_drive_send_needs_csrf_mails_owner_and_has_a_receipt() {
  _v2_boot; _v2_drive_fixture
  local body='{"action":"drive.send","target":"alpha-orch","args":{"text":"test: hello from the room"}}'
  assert_eq "$(_v2_act "$body")" "403"
  assert_eq "$(_v2_act '{"action":"drive.send","target":"nobody-orch","args":{"text":"x"}}' -H "x-cel-csrf: $TOKEN")" "400"
  assert_eq "$(_v2_act "$body" -H "x-cel-csrf: $TOKEN")" "200"
  local id; id="$(jq -r .id "$T/act.out")"
  [ -n "$id" ] && [ "$id" != null ] || { echo "no id: $(cat "$T/act.out")"; return 1; }
  local row; row="$(grep "\"$id\"" "$T/inbox/alpha.jsonl")"
  assert_eq "$(printf '%s' "$row" | jq -r '.to + " " + .from + " " + .kind')" "alpha-orch owner owner"
  assert_eq "$(_v2_get "$(_v2_url "drive/receipt?id=$id")" | jq -r .state)" "queued"
  printf '%s' "$id" > "$T/inbox/alpha.alpha-orch.cursor"
  assert_eq "$(_v2_get "$(_v2_url "drive/receipt?id=$id")" | jq -r .state)" "delivered"
  printf '{"type":"custom_message","id":"e9","parentId":"e2","customType":"cel-inbox","display":true,"content":"[%s] owner: test"}\n' "$id" >> "$SESS"
  assert_eq "$(_v2_get "$(_v2_url "drive/receipt?id=$id")" | jq -r .state)" "in-conversation"
  assert_eq "$(curl -s -o /dev/null -w '%{http_code}' "$(_v2_url 'drive/receipt?id=abc')")" "400"
  # never a pane: nothing typed
  if grep -q 'agent prompt' "$T/cel.log" 2>/dev/null; then echo "typed into a pane"; return 1; fi
  _v2_down
}

# Teardown stops and joins the CLIs the server runs as children (cel quota,
# gh), so none is still writing under $T when the fixture is removed.
test_v2_teardown_stops_and_joins_a_child_the_server_spawned() {
  _v2_boot
  cat >"$T/bin/cel" <<EOS
#!/usr/bin/env bash
if [ "\$1" = quota ]; then
  echo \$\$ > "$T/child.pid"
  sleep 30
  mkdir -p "$T/home/.cache/late" && : > "$T/home/.cache/late/x"
fi
exit 0
EOS
  chmod +x "$T/bin/cel"
  curl -s -m 5 "$(_v2_url 'usage?ws=all')" >/dev/null 2>&1 &
  local i; for i in $(seq 1 50); do [ -s "$T/child.pid" ] && break; sleep 0.1; done
  [ -s "$T/child.pid" ] || { echo "the server never ran the child"; _v2_down; return 1; }
  local pid; pid="$(cat "$T/child.pid")"
  _v2_down
  wait 2>/dev/null || true
  if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null; echo "teardown left the server's child ($pid) running"; return 1; fi
}

# Bounded waits: a check is polled until it passes, for at most the given seconds
# (the waits in test_dash_app_shell_feed_* are the same shape).
_v2_wait_for() { local n=$(( $1 * 2 )) i; shift; for i in $(seq 1 "$n"); do "$@" && return 0; sleep 0.5; done; return 1; }
# the server restarts on the same state folder: what it saved stays
_v2_relaunch() {
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  _dash_launch "$T/dash2.log" "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\",\"slug\":\"alpha/widget\"}],\"services\":[]}" "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
}
# `cel pr approvals`: counted; slow for the seconds in approvals-slow, failing while approvals-fail exists;
# each run records ok or fail in approvals.outcome
_v2_approvals_fixture() {
  cat >"$T/approvals" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/approvals.log"
[ -f "$T/approvals-slow" ] && sleep "\$(cat "$T/approvals-slow")"
if [ -f "$T/approvals-fail" ]; then echo fail >> "$T/approvals.outcome"; exit 1; fi
echo ok >> "$T/approvals.outcome"
printf '[{"ref":"widget#9","state":"approved","head":"%s"}]' "\$(cat "$T/approvals-head" 2>/dev/null || echo sha-pushed)"
EOF
  chmod +x "$T/approvals"
}
_v2_approval_runs() { local n; n="$(cat "$T/approvals.log" 2>/dev/null | wc -l)"; echo "${n// /}"; }
_v2_as_of() { _v2_get "$(_v2_url 'home?ws=all')" | jq -r '.approvals_as_of'; }
_v2_has_as_of() { local v; v="$(_v2_as_of)"; [ -n "$v" ] && [ "$v" != null ]; }
_v2_approvals_settled() { _v2_get "$(_v2_url 'home?ws=all')" | jq -e '(.loading | index("approvals") == null) and .approvals_as_of != null' >/dev/null; }
_v2_runs_past() { [ "$(_v2_approval_runs)" -gt "$1" ] || { _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; return 1; }; }
_v2_approvals_settled_with_fleet() {
  _v2_get "$(_v2_url 'home?ws=all')" | jq -e '(.loading | index("approvals") == null) and .approvals_as_of != null
    and ([.prs[] | select(.ws == "fleetws" and .repo == "gizmo")] | length == 2)' >/dev/null
}

# An approvals run takes minutes on a busy box: the page answers at once with the
# last good answer and its time, and one run at a time is in flight. A run that
# fails keeps the last good rows (an approved PR stays approved) and the home
# names approvals unavailable; each home here is computed after the failure.
_v2_approvals_held() { # [as_of]: held - unavailable named, #9 still APPROVED, and that as_of (or any)
  _v2_get "$(_v2_url 'home?ws=all')" | jq -e --arg g "${1:-}" \
    '(.unavailable | index("approvals") != null) and .approvals_as_of != null and ($g == "" or .approvals_as_of == $g) and ([.prs[] | select(.number == 9) | .review] == ["APPROVED"])' >/dev/null
}
_v2_oks() { local n; n="$(grep -c '^ok$' "$T/approvals.outcome" 2>/dev/null)"; echo "${n:-0}"; }
test_v2_approvals_a_failed_run_keeps_the_last_good_answer_with_its_time() {
  export CEL_DASH_APPROVALS_TTL_MS=1 CEL_DASH_FEED_TTL_MS=1
  _v2_boot; _v2_approvals_fixture
  _v2_wait_for 40 _v2_review_is APPROVED || { echo "no approvals answer"; _v2_down; return 1; }
  touch "$T/approvals-fail"
  local i ok=0
  for i in $(seq 1 80); do _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; grep -q '^fail$' "$T/approvals.outcome" 2>/dev/null && { ok=1; break; }; sleep 0.5; done
  [ "$ok" = 1 ] || { echo "no failed run"; _v2_down; return 1; }
  # one run at a time, so every run before the failed one has ended: the good time is fixed from here
  local oks good runs; oks="$(_v2_oks)"
  _v2_wait_for 20 _v2_approvals_held || { echo "after the failure: $(_v2_get "$(_v2_url 'home?ws=all')" | jq -c '{unavailable, approvals_as_of, review: [.prs[] | select(.number == 9) | .review]}')"; _v2_down; return 1; }
  good="$(_v2_as_of)"; runs="$(_v2_approval_runs)"
  sleep 2; _v2_get "$(_v2_url 'home?ws=all')" >/dev/null
  # still held in the back-off, at the same time, with no second run and no good run since the failure
  _v2_approvals_held "$good" || { echo "not held 2 s later: $(_v2_as_of) vs $good"; _v2_down; return 1; }
  assert_eq "$(_v2_approval_runs)" "$runs" || { _v2_down; return 1; }
  assert_eq "$(_v2_oks)" "$oks" || { _v2_down; return 1; }
  _v2_down
}

# One repo of a workspace could not be read (its rows come `unread`): the last good row stands, approvals are named
# unavailable with the time of that row, nothing is run again before the timer, and a good read clears it.
test_v2_approvals_an_unread_repo_keeps_its_last_rows_and_their_time() {
  export CEL_DASH_APPROVALS_TTL_MS=4000 CEL_DASH_FEED_TTL_MS=1
  _v2_boot; _v2_approvals_fixture
  sed -i "s|^if \[ -f \"$T/approvals-fail\" \].*|if [ -f \"$T/approvals-unread\" ]; then echo unread >> \"$T/approvals.outcome\"; printf '[{\"ref\":\"widget#9\",\"state\":\"unknown\",\"head\":null,\"unread\":true,\"reason\":\"the one read failed: HTTP 502 api_key=aaaabbbb11112222, after 9 s\"},{\"ref\":\"other#1\",\"state\":\"pending\",\"head\":\"abc\"}]'; exit 0; fi|" "$T/approvals"
  _v2_wait_for 40 _v2_review_is APPROVED || { echo "no approvals answer"; _v2_down; return 1; }
  touch "$T/approvals-unread"
  _v2_wait_for 60 _v2_approvals_held || { echo "not held: $(_v2_get "$(_v2_url 'home?ws=all')" | jq -c '{unavailable, approvals_as_of, review: [.prs[] | select(.number == 9) | .review]}')"; _v2_down; return 1; }
  local good runs; good="$(_v2_as_of)"; runs="$(_v2_approval_runs)"
  sleep 1; _v2_approvals_held "$good" || { echo "not held 1 s later: $(_v2_as_of) vs $good"; _v2_down; return 1; }
  assert_eq "$(_v2_approval_runs)" "$runs" || { _v2_down; return 1; }
  # a second unread run in a row still shows the time of the last good row
  local i; for i in $(seq 1 60); do _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; [ "$(_v2_approval_runs)" -gt "$runs" ] && break; sleep 0.3; done
  sleep 1; _v2_approvals_held "$good" || { echo "the second unread run moved the time: $(_v2_as_of) vs $good"; _v2_down; return 1; }
  # why it could not be read is in the dashboard's log, once for both runs, with no secret
  local why; why="$(grep -aF 'cel pr approvals' "$T/dash.log" | grep -aF ' failed: ')"
  assert_eq "$(sed 's/^[^ ]* //' <<<"$why")" "failed: cel pr approvals: alpha/widget unread, 1 asked: the one read failed: HTTP 502 api_key=[redacted], after 9 s" || { _v2_down; return 1; }
  rm -f "$T/approvals-unread"
  _v2_approvals_clear() { _v2_get "$(_v2_url 'home?ws=all')" | jq -e '(.unavailable | index("approvals")) == null and ([.prs[] | select(.number == 9) | .review] == ["APPROVED"])' >/dev/null; }
  _v2_wait_for 60 _v2_approvals_clear || { echo "still unavailable after a good read"; _v2_down; return 1; }
  _v2_down
}

# A solo PR cel could not read, with no young row kept, is not approved, whatever the forge says of it (b236).
_v2_approvals_unread_fixture() { # one | all: the forge says APPROVED; one repo of two, or the only one, is unread while approvals-unread exists
  local more=''; [ "$1" = one ] && more=',{"ref":"other#1","state":"pending","head":"abc"}'
  sed -i '/ABC-3-clash/s|"reviewDecision":""|"reviewDecision":"APPROVED"|' "$T/bin/gh"
  sed -i "s~^if \[ -f \"$T/approvals-fail\" \].*~if [ -f \"$T/approvals-unread\" ]; then echo unread >> \"$T/approvals.outcome\"; printf '%s' '[{\"ref\":\"widget#9\",\"state\":\"unknown\",\"head\":null,\"unread\":true}$more]'; exit 0; fi~" "$T/approvals"
}
_v2_unread_not_approved() { # <true when approvals_as_of has a time>
  grep -q '^unread$' "$T/approvals.outcome" 2>/dev/null || { _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" | jq -e --argjson t "$1" '(.loading | index("approvals")) == null and (.unavailable | index("approvals")) != null
    and (.approvals_as_of != null) == $t and ([.prs[] | select(.number == 9) | .review] == ["APPROVAL_UNAVAILABLE"])' >/dev/null
}
_v2_unread_says() { _v2_get "$(_v2_url 'home?ws=all')" | jq -c '{loading, unavailable, approvals_as_of, review: [.prs[] | select(.number == 9) | .review]}'; }
_v2_unread_cold() { # <one|all> <has a time>
  export CEL_DASH_APPROVALS_TTL_MS=4000 CEL_DASH_FEED_TTL_MS=1
  _v2_boot; _v2_approvals_fixture; _v2_approvals_unread_fixture "$1"; touch "$T/approvals-unread"
  _v2_wait_for 40 _v2_unread_not_approved "$2" || { echo "unread from the start: $(_v2_unread_says)"; _v2_down; return 1; }
  _v2_down
}
test_v2_approvals_an_unread_repo_with_no_kept_row_is_not_approved_by_the_forge() { _v2_unread_cold one true; }
test_v2_approvals_a_run_that_read_nothing_is_not_approved_by_the_forge() { _v2_unread_cold all false; }
test_v2_approvals_an_unread_row_past_its_age_is_not_approved_by_the_forge() {
  export CEL_DASH_APPROVALS_TTL_MS=1 CEL_DASH_FEED_TTL_MS=1 CEL_DASH_APPROVALS_MAX_AGE_MS=4000
  _v2_boot; _v2_approvals_fixture; _v2_approvals_unread_fixture one
  _v2_wait_for 40 _v2_has_as_of || { echo "no approvals answer"; _v2_down; return 1; }
  touch "$T/approvals-unread"
  _v2_wait_for 40 _v2_unread_not_approved true || { echo "past its age: $(_v2_unread_says)"; _v2_down; return 1; }
  _v2_down
}

# Past their age limit the rows are no answer: none is used, and the home still names approvals unavailable.
_v2_approvals_aged() {
  _v2_get "$(_v2_url 'home?ws=all')" | jq -e \
    '(.unavailable | index("approvals") != null) and .approvals_as_of == null and ([.prs[] | select(.number == 9) | .review] != ["APPROVED"])' >/dev/null
}
test_v2_approvals_older_than_their_limit_are_dropped_and_named_unavailable() {
  export CEL_DASH_APPROVALS_TTL_MS=1 CEL_DASH_FEED_TTL_MS=1 CEL_DASH_APPROVALS_MAX_AGE_MS=3000
  _v2_boot; _v2_approvals_fixture
  _v2_wait_for 40 _v2_review_is APPROVED || { echo "no approvals answer"; _v2_down; return 1; }
  touch "$T/approvals-fail"
  _v2_wait_for 40 _v2_approvals_aged || { echo "aged rows still used: $(_v2_get "$(_v2_url 'home?ws=all')" | jq -c '{unavailable, approvals_as_of}')"; _v2_down; return 1; }
  _v2_down
}

test_v2_approvals_never_start_a_second_run_while_one_runs() {
  export CEL_DASH_APPROVALS_TTL_MS=1
  _v2_boot; _v2_approvals_fixture
  echo 60 > "$T/approvals-slow"
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null
  _v2_wait_for 60 test "$(_v2_approval_runs)" -ge 1 || { echo "no run started"; _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; _v2_get "$(_v2_url 'home?ws=all')" >/dev/null
  assert_eq "$(_v2_approval_runs)" "1" || { _v2_down; return 1; }
  rm -f "$T/approvals-slow"
  _v2_wait_for 90 _v2_has_as_of || { echo "the run never answered"; _v2_down; return 1; }
  _v2_down
}

# cel pr approvals is asked for the PRs of a solo product only: a workspace
# whose products are all fleet is not asked at all (every answer would be n/a),
# and the solo workspace's run names its own PR and never the fleet repo's.
test_v2_approvals_are_asked_only_for_solo_products_prs() {
  export CEL_DASH_APPROVALS_TTL_MS=1
  _v2_boot; _v2_approvals_fixture
  mkdir -p "$T/fleetws/gizmo"
  printf 'name: fleetws\nrepos:\n  - name: gizmo\n    url: git@github.com:fleetws/gizmo.git\nproducts:\n  - name: gizmo\n    mode: fleet\n    repos: [gizmo]\n' > "$T/fleetws/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  bundle: {path: "%s/bundle"}\n  fleetws: {path: "%s/fleetws"}\n' "$T" "$T" "$T" > "$T/registry.yaml"
  # the fleet repo's PRs are on Home (so asking for them would be a real question) and approvals has settled;
  # then one more run, begun after that, is the one judged - an earlier run may predate the fleet workspace
  _v2_wait_for 60 _v2_approvals_settled_with_fleet || { echo "approvals never settled with the fleet PRs shown: $(_v2_get "$(_v2_url 'home?ws=all')" | jq -c '{loading, prs: [.prs[] | {ws, repo, number}]}')"; _v2_down; return 1; }
  local seen; seen="$(_v2_approval_runs)"
  _v2_wait_for 40 _v2_runs_past "$seen" || { echo "no run after the fleet PRs were shown"; _v2_down; return 1; }
  _v2_wait_for 40 _v2_approvals_settled || { echo "that run never settled"; _v2_down; return 1; }
  assert_contains "$(cat "$T/approvals.log")" "--workspace alpha --json widget#9" || { cat "$T/approvals.log"; _v2_down; return 1; }
  if grep -q -- '--workspace fleetws' "$T/approvals.log" || grep -q 'gizmo#' "$T/approvals.log"; then
    echo "a fleet workspace was asked: $(cat "$T/approvals.log")"; _v2_down; return 1
  fi
  _v2_down
}

# `cel gateway pools` answers the Accounts screen: a restart while it is down
# serves the last good pools with their time, never an empty answer
_v2_pools_fixture() {
  cat >"$T/pools" <<EOF
#!/usr/bin/env bash
[ -f "$T/pools-down" ] && { echo "gateway unreachable" >&2; exit 1; }
printf '%s' '{"set":true,"ok":true,"applied":true,"accounts":[],"workspaces":[],"pools":[{"name":"work","accounts":[]}],"faults":[],"warnings":[]}'
EOF
  chmod +x "$T/pools"
}
_v2_pools_answer() {
  local a; a="$(_v2_get "$(_v2_url 'accounts')")" || return 1
  printf '%s' "$a" | jq -e '[(.pools // [])[].name] == ["work"]' >/dev/null
}
_v2_pools_served() {
  local a; a="$(_v2_get "$(_v2_url 'accounts')")" || return 1
  printf '%s' "$a" | jq -e '[(.pools // [])[].name] == ["work"] and (.as_of != null)' >/dev/null
}
test_v2_accounts_pools_survive_a_restart_while_the_gateway_is_down() {
  _v2_boot; _v2_pools_fixture
  _v2_wait_for 40 _v2_pools_answer || { echo "no pools answer before the restart"; _v2_down; return 1; }
  touch "$T/pools-down"
  _v2_relaunch || { echo "relaunch failed"; return 1; }
  _v2_wait_for 40 _v2_pools_served || { echo "no saved pools with their time after the restart"; _v2_down; return 1; }
  _v2_down
}

# Backlog: a saved list serves a restart while cel is down (state stale, with its
# time), and a search is kept per query for a while: a repeat runs no cel search.
_v2_backlog_fixture() {
  cat >"$T/backlog" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/backlog.log"
[ -f "$T/backlog-down" ] && exit 1
case "\$*" in
  *--done*) printf '[]' ;;
  *--archived*) printf '[]' ;;
  *) printf '[{"id":"b1","product":"widget","title":"first item","status":"ready","rank":1}]' ;;
esac
EOF
  chmod +x "$T/backlog"
}
_v2_backlog_has_b1() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -e '[.items[].id] | index("b1") != null' >/dev/null; }
_v2_backlog_saved() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -e '([.items[].id] | index("b1") != null) and ([.products[] | select(.ws == "alpha") | .state] | index("stale") != null)' >/dev/null; }
_v2_backlog_searches() { local n; n="$(grep -c search "$T/backlog.log" 2>/dev/null)"; echo "${n:-0}"; }
test_v2_backlog_saved_list_survives_a_restart_and_a_search_is_kept_per_query() {
  export CEL_DASH_BACKLOG_TTL_MS=2000  # these watch a refresh after a failure with no file moved: the net TTL, short
  _v2_boot; _v2_backlog_fixture
  _v2_wait_for 40 _v2_backlog_has_b1 || { echo "no backlog list"; _v2_down; return 1; }
  _v2_get "$(_v2_url 'backlog/search?ws=all&q=first')" >/dev/null
  local n1 n2; n1="$(_v2_backlog_searches)"
  assert_eq "$([ "$n1" -gt 0 ] && echo yes)" "yes" || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'backlog/search?ws=all&q=first')" >/dev/null
  n2="$(_v2_backlog_searches)"
  assert_eq "$n2" "$n1" || { _v2_down; return 1; }
  touch "$T/backlog-down"
  _v2_relaunch || { echo "relaunch failed"; return 1; }
  _v2_wait_for 40 _v2_backlog_saved || { echo "no saved backlog after the restart"; _v2_down; return 1; }
  _v2_down
}

# An approval is for one head: the PR's head comes from the forge list, the approval
# from cel pr approvals, and a row for another head approves nothing.
_v2_head_fixture() { # <head the approval is for>: the PR's head is sha-pushed
  sed -i 's|"headRefName":"ABC-3-clash"|"headRefName":"ABC-3-clash","headRefOid":"sha-pushed"|' "$T/bin/gh"
  printf '%s' "$1" > "$T/approvals-head"
}
_v2_review_of_9() { _v2_get "$(_v2_url 'home?ws=all')" | jq -r '.prs[] | select(.number == 9) | .review'; }
_v2_review_is() { [ "$(_v2_review_of_9)" = "$1" ]; }
_v2_review_of_n() { _v2_get "$(_v2_url 'home?ws=all')" | jq -r --argjson n "$1" '.prs[] | select(.number == $n) | .review'; }
# A cold start, with the first approvals run still in flight, reads as still being read, never as could not be read (b239).
test_v2_a_cold_start_with_the_first_approvals_run_in_flight_reads_as_still_being_read() {
  export CEL_DASH_APPROVALS_TTL_MS=1 CEL_DASH_FEED_TTL_MS=1
  _v2_boot; _v2_approvals_fixture; echo 30 > "$T/approvals-slow"
  # the PR list arrives while the approvals run is still in flight
  _v2_wait_for 20 _v2_listed_and_still_reading || { echo "never listed while reading: $(_v2_get "$(_v2_url 'home?ws=all')" | jq -c '{loading, prs: [.prs[] | .number]}')"; _v2_down; return 1; }
  local first; first="$(_v2_review_of_9)"
  assert_eq "$first" "APPROVAL_UNREAD" || { echo "first read: $first"; _v2_down; return 1; }
  _v2_down
}
# A PR newer than the last approvals answer: the forge says APPROVED, cel has not answered for it, so it is still being read; the
# next answer that names it corrects it (b239 a1, a2).
test_v2_a_pr_newer_than_the_last_answer_is_not_approved_by_the_forge() {
  export CEL_DASH_APPROVALS_TTL_MS=1 CEL_DASH_FEED_TTL_MS=1
  _v2_boot; _v2_approvals_fixture
  sed -i '/"number":10,"title":"redo"/s|"reviewDecision":"CHANGES_REQUESTED"|"reviewDecision":"APPROVED"|' "$T/bin/gh"
  _v2_wait_for 40 _v2_ran || { echo "the approvals run never landed"; _v2_down; return 1; }
  _v2_wait_for 20 _v2_review_of_n_is 10 APPROVAL_UNREAD || { echo "newer PR reads: $(_v2_review_of_n 10)"; _v2_down; return 1; }
  cat >"$T/approvals" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/approvals.log"
echo ok >> "$T/approvals.outcome"
printf '%s' '[{"ref":"widget#10","state":"approved","head":"sha-10"},{"ref":"widget#9","state":"approved","head":"'"\$(cat "$T/approvals-head" 2>/dev/null || echo sha-pushed)"'"}]'
EOF
  _v2_wait_for 40 _v2_review_of_n_is 10 APPROVED || { echo "corrected PR reads: $(_v2_review_of_n 10)"; _v2_down; return 1; }
  _v2_down
}
_v2_review_of_n_is() { [ "$(_v2_review_of_n "$1")" = "$2" ]; }
# ONLY A READ THAT BROUGHT SOMETHING IS SAID (b131): while a cold approvals run goes on, Home names it in `loading` and the
# live feed says nothing of it; when it lands, the feed says so. A page asking on each news would else ask for ever.
test_v2_home_says_a_slow_approvals_run_once_when_it_lands() {
  _v2_boot; _v2_approvals_fixture; echo 20 > "$T/approvals-slow"
  local i n0 n1 seen="" stream
  curl -fsSN -m 60 "$(_v2_url 'live?w=/api/v2/home')" > "$T/live" & stream=$!
  for i in $(seq 1 60); do
    seen="$(_v2_get "$(_v2_url home)" | jq -c '.loading')"
    [ "$seen" = '["approvals"]' ] && break
    sleep 0.2
  done
  assert_eq "$seen" '["approvals"]' || { echo "Home never named the approvals run as its one read under way"; kill "$stream"; _v2_down; return 1; }
  sleep 4 # what landed before is said again once, 3 s on
  n0="$(grep -c '^event: changed' "$T/live")"
  for i in 1 2 3 4; do _v2_get "$(_v2_url home)" >/dev/null; done
  [ ! -s "$T/approvals.outcome" ] || { echo "the run ended before the test did: raise its 20 s"; kill "$stream"; _v2_down; return 1; }
  n1="$(grep -c '^event: changed' "$T/live")"
  assert_eq "$((n1 - n0))" 0 || { echo "the live feed spoke while the run was still going"; kill "$stream"; _v2_down; return 1; }
  for i in $(seq 1 100); do [ "$(grep -c '^event: changed' "$T/live")" -gt "$n1" ] && break; sleep 0.2; done
  [ "$(grep -c '^event: changed' "$T/live")" -gt "$n1" ] || { echo "the run landed and the live feed never said so"; kill "$stream"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url home)" | jq -c '.loading | index("approvals")')" null || { kill "$stream"; _v2_down; return 1; }
  kill "$stream" 2>/dev/null; _v2_down
}
# The classic page's /api/state never waits on a slow approvals run: it answers within the fast wait, and a PR the forge calls
# approved with no cel answer says its approval is still being read (b239 round 3).
test_v2_api_state_never_waits_on_a_slow_approvals_run() {
  export CEL_DASH_APPROVALS_TTL_MS=1 CEL_DASH_FEED_TTL_MS=1
  _v2_boot; _v2_approvals_fixture; echo 15 > "$T/approvals-slow"
  sed -i '/ABC-3-clash/s|"reviewDecision":""|"reviewDecision":"APPROVED"|' "$T/bin/gh"
  local t0 t1 body ms
  # the first ask after a start answers at once with its slow reads named loading; the next one waits for the PR list
  _v2_get "http://127.0.0.1:$DASH_PORT/api/state?ws=alpha" >/dev/null || { echo "no first /api/state answer"; _v2_down; return 1; }
  t0="$(date +%s%N)"
  body="$(_v2_get "http://127.0.0.1:$DASH_PORT/api/state?ws=alpha")" || { echo "no /api/state answer"; _v2_down; return 1; }
  t1="$(date +%s%N)"; ms=$(( (t1 - t0) / 1000000 ))
  [ "$ms" -lt 3000 ] || { echo "/api/state took ${ms} ms, waiting on the approvals run"; _v2_down; return 1; }
  jq -e '[.. | objects | select(.number? == 9 and (.review? != null)) | .review] | index("APPROVED") == null and index("APPROVAL_UNREAD") != null' <<<"$body" >/dev/null \
    || { echo "PR 9 in /api/state: $(jq -c '[.. | objects | select(.number? == 9 and (.review? != null)) | .review]' <<<"$body")"; _v2_down; return 1; }
  _v2_down
}
# A kept answer too old to stand, while a new run is already re-reading it, is still being read: never could not be read (b239 round 3).
test_v2_a_stale_answer_with_a_new_run_in_flight_reads_as_still_being_read() {
  export CEL_DASH_APPROVALS_TTL_MS=1 CEL_DASH_FEED_TTL_MS=1 CEL_DASH_APPROVALS_MAX_AGE_MS=1500
  _v2_boot; _v2_approvals_fixture
  _v2_wait_for 40 _v2_review_is APPROVED || { echo "no approvals answer"; _v2_down; return 1; }
  echo 30 > "$T/approvals-slow"
  sleep 2; _v2_get "$(_v2_url 'home?ws=all')" >/dev/null
  _v2_wait_for 20 _v2_review_is APPROVAL_UNREAD || { echo "stale answer with a run in flight reads: $(_v2_review_of_9)"; _v2_down; return 1; }
  _v2_down
}
_v2_listed_and_still_reading() { _v2_get "$(_v2_url 'home?ws=all')" | jq -e '(.loading | index("approvals") != null) and ([.prs[] | select(.number == 9)] | length == 1)' >/dev/null; }
# A cel product's PR whose approvals read failed with no answer kept is never approved, though the forge says APPROVED (b239): it
# is "could not be read", and the page says so.
test_v2_a_cel_pr_with_no_answer_after_a_failed_read_is_never_approved_by_the_forge() {
  export CEL_DASH_APPROVALS_TTL_MS=1 CEL_DASH_FEED_TTL_MS=1
  _v2_boot; _v2_approvals_fixture; touch "$T/approvals-fail"
  sed -i '/ABC-3-clash/s|"reviewDecision":""|"reviewDecision":"APPROVED"|' "$T/bin/gh"
  local i ok=0
  for i in $(seq 1 80); do _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; grep -q '^fail$' "$T/approvals.outcome" 2>/dev/null && { ok=1; break; }; sleep 0.5; done
  [ "$ok" = 1 ] || { echo "no failed run"; _v2_down; return 1; }
  _v2_wait_for 20 _v2_review_is APPROVAL_UNAVAILABLE || { echo "review of 9: $(_v2_review_of_9)"; _v2_down; return 1; }
  _v2_down
}
_v2_ran() { _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; grep -q '^ok$' "$T/approvals.outcome" 2>/dev/null; }
test_v2_an_approval_for_an_old_head_does_not_approve_the_pushed_pr() {
  export CEL_DASH_APPROVALS_TTL_MS=1
  _v2_boot; _v2_approvals_fixture; _v2_head_fixture sha-old
  _v2_wait_for 40 _v2_ran || { echo "the approvals run never landed"; _v2_down; return 1; }
  assert_eq "$(_v2_review_of_9)" "APPROVAL_UNREAD" || { _v2_down; return 1; }
  _v2_down
}
test_v2_an_approval_for_the_current_head_approves_the_pr() {
  export CEL_DASH_APPROVALS_TTL_MS=1
  _v2_boot; _v2_approvals_fixture; _v2_head_fixture sha-pushed
  _v2_wait_for 40 _v2_review_is APPROVED || { echo "the current head was not approved"; _v2_down; return 1; }
  _v2_down
}

# The gateway goes down while the server runs: the last good pools stay, with their
# time and cel's words, and a restart serves the same time - never the failure as fresh.
_v2_gateway_failed() { _v2_get "$(_v2_url 'accounts')" | jq -e '.error != null' >/dev/null; }
_v2_pools_as() { _v2_get "$(_v2_url 'accounts')" | jq -e --arg g "$1" '[(.pools // [])[].name] == ["work"] and .as_of == $g' >/dev/null; }
test_v2_a_gateway_outage_while_the_server_runs_keeps_the_last_good_pools_and_their_time() {
  export CEL_DASH_RUNS_TTL_MS=1
  _v2_boot; _v2_pools_fixture
  _v2_wait_for 40 _v2_pools_answer || { echo "no pools answer"; _v2_down; return 1; }
  local good
  touch "$T/pools-down"
  _v2_wait_for 40 _v2_gateway_failed || { echo "the outage never showed"; _v2_down; return 1; }
  # the outage has shown: no run succeeds now, so the last good time stays put
  good="$(_v2_get "$(_v2_url 'accounts')" | jq -r '.as_of')"
  assert_contains "$good" "T" || { _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'accounts')" | jq -c '[[(.pools // [])[].name], .as_of, (.unavailable | index("gateway") != null)]')" "[[\"work\"],\"$good\",true]" || { _v2_down; return 1; }
  _v2_relaunch || { echo "relaunch failed"; return 1; }
  _v2_wait_for 40 _v2_pools_as "$good" || { echo "a restart did not serve the last good time"; _v2_down; return 1; }
  assert_eq "$(jq -c '(.v | has("error"))' "$T/state/dash-saved/accounts.gateway.json")" "false" || { _v2_down; return 1; }
  _v2_down
}

# A saved backlog keeps its cap: older than the live stale limit, it is unavailable.
test_v2_a_saved_backlog_older_than_the_stale_cap_is_unavailable() {
  _v2_boot; _v2_backlog_fixture
  local d="$T/state/dash-saved" at; at="$(_v2_ago 7200)"
  mkdir -p "$d"
  jq -n --arg at "$at" '{at: $at, v: {open: [{id: "b9", product: "widget", title: "old", status: "ready", rank: 1}], done: []}}' > "$d/backlog.alpha.json"
  touch "$T/backlog-down"
  _v2_wait_for 40 _v2_backlog_unavailable || { echo "an old saved list stayed stale"; _v2_down; return 1; }
  _v2_down
}
_v2_backlog_unavailable() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -e '.unavailable | index("backlog:alpha") != null' >/dev/null; }
# A saved backlog past its stale limit is loading, not unavailable, while the live read that would refresh it has not
# failed: the read is still running. Only a live read that fails makes it unavailable.
_v2_backlog_slow_fixture() {
  cat >"$T/backlog" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/backlog.log"
while [ -f "$T/backlog-slow" ]; do sleep 0.2; done
[ -f "$T/backlog-down" ] && exit 1
case "\$*" in
  *--done*) printf '[]' ;;
  *--archived*) printf '[]' ;;
  *) printf '[{"id":"b1","product":"widget","title":"first item","status":"ready","rank":1}]' ;;
esac
EOF
  chmod +x "$T/backlog"
}
_v2_backlog_alpha_state() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -r '[.products[] | select(.ws == "alpha") | .state][0] // "none"'; }
_v2_backlog_alpha_is() { [ "$(_v2_backlog_alpha_state)" = "$1" ]; }
test_v2_a_saved_backlog_past_the_stale_cap_is_loading_while_its_live_read_runs() {
  _v2_boot; _v2_backlog_slow_fixture
  local d="$T/state/dash-saved" at; at="$(_v2_ago 7200)"
  mkdir -p "$d"
  jq -n --arg at "$at" '{at: $at, v: {open: [{id: "b9", product: "widget", title: "old", status: "ready", rank: 1}], done: []}}' > "$d/backlog.alpha.json"
  touch "$T/backlog-slow"
  _v2_wait_for 40 _v2_backlog_alpha_is loading || { echo "the slow read did not show loading: $(_v2_backlog_alpha_state)"; _v2_down; return 1; }
  sleep 1
  _v2_backlog_alpha_is loading || { echo "loading became $(_v2_backlog_alpha_state) while the read ran"; _v2_down; return 1; }
  touch "$T/backlog-down"; rm -f "$T/backlog-slow" # down first: the one list that is waiting must not wake to a good answer
  _v2_wait_for 60 _v2_backlog_unavailable || { echo "the failed read did not show unavailable: $(_v2_backlog_alpha_state)"; _v2_down; return 1; }
  _v2_down
}

# A copy saved just before a restart (the usual case: cel update restarts the dashboard) is shown as read while its
# refresh runs - never "Couldn't refresh" before a refresh has failed; once one fails it is stale, as of its time.
test_v2_a_young_saved_backlog_is_read_while_its_refresh_runs_and_stale_once_it_fails() {
  export CEL_DASH_BACKLOG_TTL_MS=2000  # these watch a refresh after a failure with no file moved: the net TTL, short
  _v2_boot; _v2_backlog_slow_fixture
  local d="$T/state/dash-saved" at; at="$(_v2_ago 30)"
  mkdir -p "$d"
  jq -n --arg at "$at" '{at: $at, v: {open: [{id: "b9", product: "widget", title: "old", status: "ready", rank: 1}], done: []}}' > "$d/backlog.alpha.json"
  touch "$T/backlog-slow"
  _v2_wait_for 40 _v2_backlog_alpha_is read || { echo "the young saved list while its refresh ran: $(_v2_backlog_alpha_state)"; _v2_down; return 1; }
  sleep 1
  _v2_backlog_alpha_is read || { echo "read became $(_v2_backlog_alpha_state) while the refresh ran"; _v2_down; return 1; }
  touch "$T/backlog-down"; rm -f "$T/backlog-slow"
  _v2_wait_for 60 _v2_backlog_alpha_is stale || { echo "the failed refresh did not show stale: $(_v2_backlog_alpha_state)"; _v2_down; return 1; }
  _v2_down
}


# A linked PR cel gave no url for (a link made by `cel backlog link` keeps url null) gets its forge's own address: a
# GitHub repo's pull page, a Forgejo repo's pulls page, both under the repo's declared url.
_v2_links_fixture() {
  cat >"$T/backlog" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/backlog.log"
case "\$*" in
  *--done*|*--archived*) printf '[]' ;;
  *--workspace\ bundle*) printf '[{"id":"b1","product":"shop","title":"bundled item","status":"ready","rank":1,"prs":[{"repo":"tool","number":7,"url":null}]}]' ;;
  *) printf '[{"id":"b1","product":"widget","title":"first item","status":"ready","rank":1,"prs":[{"repo":"widget","number":7,"url":null}]}]' ;;
esac
EOF
  chmod +x "$T/backlog"
  printf 'name: bundle\nrepos:\n  - {name: tool, url: "git@forge.example.invalid:team/tool.git", forge: forgejo, host: forge.example.invalid}\n' > "$T/bundle/workspace.yaml"
}
_v2_links_ready() { _v2_get "$(_v2_url 'backlog?ws=all')" | jq -e '[.items[].prs[0].url] | length == 2 and all(. != null)' >/dev/null; }
test_v2_a_linked_pr_with_no_url_from_cel_gets_its_forge_address() {
  _v2_boot; _v2_links_fixture
  _v2_wait_for 10 _v2_links_ready || { echo "no forge links"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'backlog?ws=all')" | jq -c '[.items[] | [.ws, .prs[0].url]] | sort')" \
    '[["alpha","https://github.com/alpha/widget/pull/7"],["bundle","https://forge.example.invalid/team/tool/pulls/7"]]' || { _v2_down; return 1; }
  _v2_down
}

# A change that lands while a backlog read is in flight: the read that answers the change starts after the read in flight,
# which answered the order from before it, so the feed after the change has the change. The first open list is held 3 s.
_v2_order_fixture() {
  printf 'b1' > "$T/top"
  cat >"$T/backlog" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/backlog.log"
item() {
  if [ "\$1" = b2 ]; then printf '[{"id":"b2","product":"widget","title":"second item","status":"ready","rank":1},{"id":"b1","product":"widget","title":"first item","status":"ready","rank":2}]'
  else printf '[{"id":"b1","product":"widget","title":"first item","status":"ready","rank":1},{"id":"b2","product":"widget","title":"second item","status":"ready","rank":2}]'; fi
}
case "\$*" in
  "backlog rank "*) [ "\$4" = 1 ] && printf '%s' "\$3" > "$T/top"; printf 'ok' ;;
  *--done*|*--archived*) printf '[]' ;;
  *) top="\$(cat "$T/top")"
     if [ -f "$T/slow" ]; then rm -f "$T/slow"; out="\$(item "\$top")"; sleep 3; printf '%s' "\$out"; else item "\$top"; fi ;;
esac
EOF
  chmod +x "$T/backlog"
}
test_v2_a_change_landing_while_a_backlog_read_is_in_flight_is_in_the_read_after_it() {
  _v2_boot; _v2_order_fixture
  touch "$T/slow"
  _v2_get "$(_v2_url 'backlog?ws=alpha')" >/dev/null
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d '{"ws":"alpha","product":"widget","id":"b2","action":"rank","rank":1}' "$(_v2_url backlog/act)")" 200 || { _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -r '[.items[].id] | join(",")')" "b2,b1" || { _v2_down; return 1; }
  _v2_down
}

# An archive that cannot be read keeps the last one read, still shown as archived, and the feed names it until it reads again.
_v2_archive_fixture() {
  cat >"$T/backlog" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/backlog.log"
case "\$*" in
  *--done*) printf '[]' ;;
  *--archived*) [ -f "$T/archive-down" ] && exit 1; printf '[{"id":"b1","product":"widget","title":"first item","status":"ready","rank":1},{"id":"a9","product":"widget","title":"old idea","status":"dropped","rank":null}]' ;;
  *) printf '[{"id":"b1","product":"widget","title":"first item","status":"ready","rank":1}]' ;;
esac
EOF
  chmod +x "$T/backlog"
}
_v2_archive_kept() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -e '([.items[] | select(.archived == true) | .id] == ["a9"]) and ([.items[].id] | sort == ["a9", "b1"])' >/dev/null; }
_v2_archive_named() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -e '.unavailable | index("archive:alpha") != null' >/dev/null; }
_v2_archive_unnamed() { ! _v2_archive_named; }
test_v2_an_archive_that_cannot_be_read_keeps_the_last_one_and_is_named() {
  export CEL_DASH_BACKLOG_TTL_MS=1
  _v2_boot; _v2_archive_fixture
  _v2_wait_for 40 _v2_archive_kept || { echo "the archive never showed"; _v2_down; return 1; }
  _v2_archive_unnamed || { echo "a read archive was named unavailable"; _v2_down; return 1; }
  touch "$T/archive-down"
  _v2_wait_for 40 _v2_archive_named || { echo "a failed archive read was not named"; _v2_down; return 1; }
  _v2_archive_kept || { echo "the last archive was dropped by the failed read"; _v2_down; return 1; }
  rm -f "$T/archive-down"
  _v2_wait_for 40 _v2_archive_unnamed || { echo "the archive stayed named after it read again"; _v2_down; return 1; }
  _v2_down
}

# THE SPAWN BUDGET (b167). The dashboard server used to run cel, yq or bash on every read of every
# feed, which cost most of a core with one page open and a good part of one with none. The server's
# children are counted (tests/lib/spawn-count.mjs) over a fixed 60 s window on fixture data: one page
# polling as the Home screen does may start at most 20 a minute, and no page at most 5. A cold start
# is not counted: the page is opened first and given 20 s to fill each feed's cache. The hourly skills
# audit (`cel skills audit --tick`, first run 60 s after start, then a re-read of the feeds) is not a
# per-minute cost, and it runs only for a server with no agent mark: in CI it fell inside the window
# (9 children), on an agent's box it never ran. So its first run is put past the window here.
_v2_fail() { printf '%s\n' "$1" >&2; _v2_down; exit 1; }
SPAWN_PAGE_MAX=${SPAWN_PAGE_MAX:-20}
SPAWN_IDLE_MAX=${SPAWN_IDLE_MAX:-5}
# The live box has multiple products, active lanes, reviews, runs, and a
# workspace with no pipelines or products directory yet. Keep all primary
# inputs still while unrelated bookkeeping continues in .cel.
_v2_home_world() {
  local w p d r working archived
  mkdir -p "$T/sandbox/.cel"
  printf '  sandbox: {path: "%s/sandbox"}\n' "$T" >> "$T/registry.yaml"
  printf 'name: sandbox\nrepos: []\n' > "$T/sandbox/workspace.yaml"
  # the world's pipelines are the documented example, which names the box's reviewer and QA agent
  mkdir -p "$XDG_DATA_HOME/cel/shared" && printf '%s\n' 'version: 1' 'agents:' '  - name: reviewer' '    kind: reviewer' '  - name: qa' '    kind: qa' '    focus: browser' > "$XDG_DATA_HOME/cel/shared/agents.yaml"
  for w in alpha bundle; do
    printf 'products:\n' >> "$T/$w/workspace.yaml"
    printf 'me: owner\n' > "$T/$w/workspace.local.yaml"
    for p in "$w-app" "$w-web"; do
      printf '  - {name: %s, mode: solo, repos: []}\n' "$p" >> "$T/$w/workspace.yaml"
      d="$T/$w/.cel/products/$p"; r="$T/$w/.cel/runs/$p/261207-100000-a1b2"
      mkdir -p "$d" "$r" "$T/$w/.cel/pipelines" "$T/$w/.cel/solo/$p/lane-ui"
      jq -nc --arg p "$p" '
        def item($n; $status): {id: ("b" + ($n|tostring)), rank:$n, title:$status, status:$status, rev:1,
          acceptance:[], prs:[], created_at:"2026-12-01T00:00:00Z", updated_at:"2026-12-07T00:00:00Z"};
        {product:$p, next:4, items:[item(1;"ready"),item(2;"landed")]},
        {product:$p, next:4, items:[item(3;"accepted")]}' | {
          IFS= read -r working; printf '%s\n' "$working" > "$d/backlog.yaml"
          IFS= read -r archived; printf '%s\n' "$archived" > "$d/backlog.archive.yaml"
        }
      awk -v p="$p" '/^```yaml$/ && !seen {seen=on=1; next} on && /^```$/ {exit} on {sub(/^pipeline: celestial$/, "pipeline: " p); print}' "$CEL_ROOT/docs/pipelines.md" > "$T/$w/.cel/pipelines/$p.yaml"
      yq -c '{seq:1,at:"2026-12-07T10:00:00Z",by:"owner",event:"run_created",pipeline:.,start:"owner",input:{}}' "$T/$w/.cel/pipelines/$p.yaml" > "$r/events.jsonl"
      _v2_rex "$p-ui" pi working "$T/$w/.cel/solo/$p/lane-ui" "$T/$w" solo
    done
  done
}
_v2_bookkeeping() {
  local i
  for i in 1 2 3 4; do
    sleep 13
    printf '{}\n' > "$T/alpha/.cel/solo-reviews.json"
    printf '{}\n' > "$T/sandbox/.cel/heartbeat.tmp"
    mv "$T/sandbox/.cel/heartbeat.tmp" "$T/sandbox/.cel/heartbeat.json"
  done
}
_v2_spawns_in_window() { # <with a page: 1|0> -> the number of children the server started in a 60 s window
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_SKILLS_AUDIT_FIRST_MS=3600000
  _V2_HOME_WORLD=1 _v2_boot || return 1
  if [ "$1" = 1 ]; then
    node "$CEL_ROOT/tests/lib/dash-page.mjs" "$DASH_PORT" 20 >/dev/null
    # A fast empty or failed feed must not pass this gate. News has already
    # populated the backlog cache; inspect it once outside the timed window.
    _v2_get "$(_v2_url 'backlog?ws=all')" | jq -e '(.items | length) == 12 and ([.products[] | select(.done == 1 and .archived == 1)] | length) == 4' >/dev/null || _v2_fail 'expected open, done and archived items in four products'
    _v2_get "$(_v2_url 'runs?ws=all')" | jq -e '(.runs | length) == 4 and all(.runs[]; .steps | index("running") == null) and ([.products[] | select(.pipeline == "valid")] | length) == 4' >/dev/null || _v2_fail 'expected four pipelines with runs'
  fi
  sleep "$([ "$1" = 1 ] && echo 0 || echo 20)"
  local before cpu ticks; before="$(wc -l < "$CEL_SPAWN_LOG")"
  ticks=$(getconf CLK_TCK)
  cpu=$(awk '{print $14+$15+$16+$17}' "/proc/$DASH_PID/stat")
  _v2_bookkeeping &
  local bookkeeping=$!
  if [ "$1" = 1 ]; then node "$CEL_ROOT/tests/lib/dash-page.mjs" "$DASH_PORT" 60 >"$T/page.out"; else sleep 60; fi
  wait "$bookkeeping" || return 1
  SPAWN_TOTAL=$(( $(wc -l < "$CEL_SPAWN_LOG") - before ))
  local after; after=$(awk '{print $14+$15+$16+$17}' "/proc/$DASH_PID/stat")
  echo "CPU (server + reaped children): $(awk -v delta="$((after-cpu))" -v ticks="$ticks" 'BEGIN {printf "%.2f",100*delta/(60*ticks)}')%" >&2
  echo "spawns in 60 s: $SPAWN_TOTAL (page=$1)" >&2
  SPAWN_LOG_COPY="$(tail -n "$SPAWN_TOTAL" "$CEL_SPAWN_LOG" | awk '{print $2, $3, $4}' | sort | uniq -c | sort -rn | head -12)"
  [ "$1" != 1 ] || assert_eq "$(awk '{print $2}' "$T/page.out")" "0"
  # The steady cost is the occasional fleet/quota/gateway refresh. A
  # repeated local read is a regression even if it fits under the cap.
  if [ "$1" = 1 ]; then
    local repeats
    repeats="$(tail -n "$SPAWN_TOTAL" "$CEL_SPAWN_LOG" | grep -E 'cel_alias_norm| yq | backlog list | pipeline (validate|run list)' || true)"
    [ -z "$repeats" ] || _v2_fail "unchanged local inputs re-read ($SPAWN_TOTAL children, limit $SPAWN_PAGE_MAX):
$SPAWN_LOG_COPY"
  fi
  rm -f "$CEL_SPAWN_LOG"
}
test_v2_one_open_page_starts_at_most_20_children_a_minute() {
  _v2_spawns_in_window 1
  [ "$SPAWN_TOTAL" -le "$SPAWN_PAGE_MAX" ] || _v2_fail "one page started $SPAWN_TOTAL children in 60 s (limit $SPAWN_PAGE_MAX):
$SPAWN_LOG_COPY"
  _v2_down
}
test_v2_no_open_page_starts_at_most_5_children_a_minute() {
  _v2_spawns_in_window 0
  [ "$SPAWN_TOTAL" -le "$SPAWN_IDLE_MAX" ] || _v2_fail "with no page the server started $SPAWN_TOTAL children in 60 s (limit $SPAWN_IDLE_MAX):
$SPAWN_LOG_COPY"
  _v2_down
}

# EACH FEED READS ITS SOURCE ONCE PER CHANGE (b167). A feed asked again with nothing changed starts no
# child; the change of a file it reads is picked up by the next ask. The children are counted from the
# server's own spawn log (tests/lib/spawn-count.mjs).
_v2_spawned() { local n; n="$(grep -c -- "$1" "$CEL_SPAWN_LOG" 2>/dev/null)"; echo "${n:-0}"; }
_v2_total_spawned() { wc -l < "$CEL_SPAWN_LOG"; }
test_v2_a_feed_asked_again_with_no_change_starts_no_child_and_a_change_is_picked_up() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REREAD_FLOOR_MS=200
  _v2_boot || return 1
  _v2_backlog_fixture
  local run="$T/alpha/.cel/runs/widget/261208-090000-a1b2"
  mkdir -p "$T/alpha/.cel/products/widget" "$T/alpha/.cel/pipelines" "$T/alpha/.cel/checkpoint" "$run"
  : > "$T/alpha/.cel/products/widget/backlog.yaml"; : > "$T/alpha/.cel/pipelines/widget.yaml"; : > "$run/events.jsonl"
  local feeds="decisions?ws=alpha backlog?ws=alpha runs?ws=alpha pipelines?ws=alpha checkpoint?ws=alpha shell?ws=alpha news?ws=alpha home?ws=alpha usage fleet services hosts"
  # Talk's own feeds, outside /api/v2: its status, and an earlier talk opened for its transcript
  local tk="$T/alpha/.cel/products/widget/lead/talks/2026-12-06-0a1b2c3d.md"
  mkdir -p "$T/state/talk/sessions" "${tk%/*}"
  printf '# Talk\n\n## Transcript\n\nOwner: Can we drop passwords?\nVoice: I have drafted a magic link item.\n' > "$tk"
  printf '{"id":"0a1b2c3d","ws":"alpha","product":"widget","to":"lead","who":"owner","at":"2026-12-06T09:00:00.000Z","ended":"2026-12-06T09:05:00.000Z","settled":{"minutes":5,"at":"2026-12-06T09:05:00.000Z"},"minutes":10,"drafts":[],"sent":"1","file":"%s"}\n' "$tk" > "$T/state/talk/sessions/0a1b2c3d.json"
  local talk="http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha http://127.0.0.1:$DASH_PORT/api/talk/session?ws=alpha&id=0a1b2c3d&lines=1"
  assert_eq "$(_v2_get "http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha" | jq -r '[.products[].talks[].id] | join(",")')" "0a1b2c3d"
  assert_eq "$(_v2_get "http://127.0.0.1:$DASH_PORT/api/talk/session?ws=alpha&id=0a1b2c3d&lines=1" | jq -r '[.lines[].who] | join(",")')" "owner,model"
  local f i
  # warm: every feed asked until none is still reading
  for i in 1 2 3; do for f in $feeds; do _v2_get "$(_v2_url "$f")" >/dev/null || true; done; for f in $talk; do _v2_get "$f" >/dev/null || true; done; sleep 1; done
  local before; before="$(_v2_total_spawned)"
  for i in 1 2 3; do for f in $feeds; do _v2_get "$(_v2_url "$f")" >/dev/null || true; done; for f in $talk; do _v2_get "$f" >/dev/null || true; done; sleep 1; done
  [ "$(_v2_total_spawned)" = "$before" ] || _v2_fail "feeds asked again with nothing changed started $(( $(_v2_total_spawned) - before )) children: $(tail -n +$((before + 1)) "$CEL_SPAWN_LOG" | awk '{print $2, $3, $4}' | sort | uniq -c | sort -rn | head -8)"

  # a decision arrives in the inbox file: the next ask lists it, and cel decide list ran again
  local d0; d0="$(_v2_spawned 'decide list')"
  printf '{"id":"1000000000000000019","ts":"%s","kind":"decision","to":"owner","asker":"widget-orch","title":"Pick a colour","options":[{"label":"red","tradeoff":"loud"},{"label":"blue","tradeoff":"calm"}],"context":"The launch page needs a colour before the beta goes out and the beta waits on it."}\n' "$(_v2_ago 5)" >> "$T/inbox/alpha.jsonl"
  assert_eq "$(_v2_get "$(_v2_url 'decisions?ws=alpha')" | jq '[.items[].id] | index("1000000000000000019") != null')" "true"
  [ "$(_v2_spawned 'decide list')" -gt "$d0" ] || _v2_fail "a new decision did not make decide list run again"
  # a backlog file moves: the list is read again and the new title shows
  sleep 0.3
  sed -i 's/first item/second item/' "$T/backlog"; touch "$T/alpha/.cel/products/widget/backlog.yaml"
  assert_eq "$(_v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -r '[.items[].title] | join(",")')" "second item"
  # a pipeline file and a run's record move: validate and the run list are read again
  local v0 r0; v0="$(_v2_spawned 'pipeline validate')"; r0="$(_v2_spawned 'pipeline run')"
  sleep 0.3; touch "$T/alpha/.cel/pipelines/widget.yaml" "$run/events.jsonl"
  _v2_get "$(_v2_url 'runs?ws=alpha')" >/dev/null; _v2_get "$(_v2_url 'pipelines?ws=alpha')" >/dev/null
  [ "$(_v2_spawned 'pipeline validate')" -gt "$v0" ] || _v2_fail "a moved pipeline file did not make validate run again"
  [ "$(_v2_spawned 'pipeline run')" -gt "$r0" ] || _v2_fail "a moved run record did not make the run list run again"
  rm -f "$CEL_SPAWN_LOG"
  _v2_down
}

# asks each feed until <seconds> have passed
_v2_ask_for() { # <seconds> <feed>...
  local end=$(( $(date +%s) + $1 )) f; shift
  while [ "$(date +%s)" -lt "$end" ]; do for f in "$@"; do _v2_get "$(_v2_url "$f")" >/dev/null || true; done; sleep 0.3; done
}
# asks <feed> until <jq filter> is true, for up to 10 s
_v2_until() { # <feed> <jq filter>
  local i; for i in $(seq 1 30); do _v2_get "$(_v2_url "$1")" 2>/dev/null | jq -e "$2" >/dev/null 2>&1 && return 0; sleep 0.3; done; return 1
}
# HOME'S FLEET AND AGENT RESOURCES ARE KEYED ON THE ROSTER (b221), not on a 30 s timer: with no receipt, mail or
# workspace file moved, neither is read again; a moved receipt or a new message reads them. `cel fleet` can answer a
# change with the document from before it (its own cache, refilled behind), so that one is read again until a newer one.
test_v2_homes_fleet_and_agent_resources_are_read_again_only_when_the_roster_moves() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REREAD_FLOOR_MS=200 CEL_DASH_HELD_STAMP_MS=700
  _v2_boot || return 1
  mv "$T/bin/cel" "$T/bin/cel.base"
  cat > "$T/bin/cel" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "fleet --json") cat "$T/fleet.json"; exit 0 ;;
  "agent list --json --resources") printf '%s\n' "\$*" >> "$T/cel.log"; printf '{"result":{"agents":[]}}'; exit 0 ;;
esac
exec "$T/bin/cel.base" "\$@"
EOF
  chmod +x "$T/bin/cel"
  _fleet() { # <worktrees> <generated_at>
    printf '{"generated_at":"%s","workspaces":[{"name":"alpha","units":[{"name":"widget","mode":"solo","repos":["widget"],"solo_worktrees":%s}],"orchestrators":[]}]}' "$2" "$1" > "$T/fleet.n" && mv "$T/fleet.n" "$T/fleet.json"
  }
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\nproducts:\n  - name: widget\n    mode: solo\n    repos: [widget]\n' > "$T/alpha/workspace.yaml"
  _fleet 3 2099-01-01T00:00:00Z
  _v2_until 'home?ws=alpha' '.products[0].worktrees == 3' || _v2_fail "Home never showed the fleet's worktrees: $(_v2_get "$(_v2_url 'home?ws=alpha')" | jq -c '.products')"
  _v2_ask_for 4 'home?ws=alpha'
  local f0 r0 res0; f0="$(_v2_spawned 'fleet --json')"; r0="$(_v2_spawned 'agent list --json')"
  res0="$(grep -c -- '^agent list --json --resources' "$T/cel.log")"
  _v2_ask_for 4 'home?ws=alpha'
  [ "$(_v2_spawned 'fleet --json')" = "$f0" ] || _v2_fail "with nothing changed cel fleet ran again: $f0 -> $(_v2_spawned 'fleet --json')"
  [ "$(_v2_spawned 'agent list --json')" = "$r0" ] || _v2_fail "with nothing changed cel agent list ran again: $r0 -> $(_v2_spawned 'agent list --json')"
  # a launch receipt appears: both are read again, and the fleet's new answer shows
  _fleet 4 2099-01-01T00:00:00Z
  mkdir -p "$T/rex"; printf '{"pid":1}' > "$T/rex/widget-orch.json"
  _v2_until 'home?ws=alpha' '.products[0].worktrees == 4' || _v2_fail "a moved receipt did not make Home read the fleet again"
  # (the page never waits on the resources read, so it is started by an ask after the change)
  _v2_ask_for 3 'home?ws=alpha'
  [ "$(grep -c -- '^agent list --json --resources' "$T/cel.log")" -gt "$res0" ] || _v2_fail "a moved receipt did not make the resources read run again: still $res0"
  # a message arrives, and cel fleet first answers with the document from before it: it is read again until the newer one
  _fleet 5 2020-01-01T00:00:00Z
  printf '{"id":"1000000000000000005","ts":"%s","to":"widget-orch","from":"alpha-orch","kind":"status","message":"hello"}\n' "$(_v2_ago 1)" >> "$T/inbox/alpha.jsonl"
  _v2_until 'home?ws=alpha' '.products[0].worktrees == 5' || _v2_fail "new mail did not make Home read the fleet again"
  _fleet 6 2099-01-01T00:00:00Z
  _v2_until 'home?ws=alpha' '.products[0].worktrees == 6' || _v2_fail "a fleet document from before the change was kept"
  _v2_ask_for 2 'home?ws=alpha'; f0="$(_v2_spawned 'fleet --json')"
  _v2_ask_for 3 'home?ws=alpha'
  [ "$(_v2_spawned 'fleet --json')" = "$f0" ] || _v2_fail "once the newer document was read cel fleet kept running"
  rm -f "$CEL_SPAWN_LOG"
  _v2_down
}

# A SLOW RE-READ OF THE ROSTER BLANKS NOBODY (b131). An agent changes while cel is slow: every answer Home gives until the
# roster is read keeps the agents it had, and the change then shows.
test_v2_home_keeps_its_agents_while_a_changed_roster_is_read() {
  export CEL_DASH_REREAD_FLOOR_MS=200 CEL_DASH_SNAPSHOT_FAST_MS=300 CEL_DASH_HELD_STAMP_MS=700
  _v2_boot || return 1
  mkdir -p "$T/alpha/.cel/solo/widget/lane-ui" "$T/alpha/.cel/solo/widget/lane-api"
  _v2_rex widget-ui claude working "$T/alpha/.cel/solo/widget/lane-ui" "$T/alpha" solo
  _v2_until 'home?ws=alpha' '(.loading | index("agents") | not) and any(.agents[]; .name == "widget-ui")' || _v2_fail "Home never showed its agent: $(_v2_get "$(_v2_url 'home?ws=alpha')" | jq -c '[.loading, .agents]')"
  local i body shown=0
  # the roster is the real cel's, which asks this herdr: slower than the page's 300 ms wait
  mv "$T/bin/herdr" "$T/bin/herdr.base"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/slow.log"\nsleep 2\nexec "%s/bin/herdr.base" "$@"\n' "$T" "$T" > "$T/bin/herdr"; chmod +x "$T/bin/herdr"
  _v2_rex widget-api claude working "$T/alpha/.cel/solo/widget/lane-api" "$T/alpha" solo
  for i in $(seq 1 120); do
    body="$(_v2_get "$(_v2_url 'home?ws=alpha')")"
    jq -e '(.loading | index("agents") | not) and any(.agents[]; .name == "widget-ui")' <<<"$body" >/dev/null \
      || { _v2_fail "ask $i lost the agent while the roster was read again: $(jq -c '[.loading, [.agents[].name]]' <<<"$body")"; return 1; }
    jq -e 'any(.agents[]; .name == "widget-api")' <<<"$body" >/dev/null && { shown=1; break; }
    sleep 0.2
  done
  [ "$shown" = 1 ] || _v2_fail "the new agent never showed"
  grep -q 'agent list' "$T/slow.log" || _v2_fail "the slow read was never made, so this proved nothing"
  _v2_down
}

# THE FEEDS WITH NO CHANGE TEST BEFORE b221. Usage and Accounts read the providers, which no file shows: nothing is
# spawned within the timer, and its end picks the change up. News and the shell read files: a change shows at once.
test_v2_usage_accounts_news_and_shell_start_nothing_until_their_source_changes() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs"
  export CEL_DASH_REREAD_FLOOR_MS=200 CEL_DASH_SLOW_FEED_TTL_MS=500 CEL_DASH_QUOTA_TTL_MS=12000 CEL_DASH_POOLS_TTL_MS=12000
  _v2_boot || return 1
  # where the server looks for the sandboxes (its HOME is the fixture's)
  local sb="${XDG_DATA_HOME:-$HOME/.local/share}/cel/sandbox" month; month="$(date -u +%Y-%m)"
  rm -rf "$sb"; mkdir -p "$sb/receipts"
  printf '{"state":"started"}' > "$sb/receipts/sb-1.json"
  printf '{"month":"%s","usd":1.5}\n' "$month" > "$sb/spend.jsonl"
  _v2_backlog_fixture
  mkdir -p "$T/alpha/.cel/products/widget"; : > "$T/alpha/.cel/products/widget/backlog.yaml"
  _pools() { printf '#!/usr/bin/env bash\nprintf %%s %q\n' '{"set":true,"ok":true,"applied":true,"faults":[],"warnings":[],"default_pool":"'"$1"'","default_overflow":null,"pools":[],"accounts":[],"workspaces":[]}' > "$T/pools.n"; chmod +x "$T/pools.n"; mv "$T/pools.n" "$T/pools"; }
  _quota() { printf '{"subscriptions":[{"provider":"claude","label":"%s","windows":[]}]}' "$1" > "$T/quota.json"; }
  _pools one; _quota one@example.invalid
  local feeds="usage accounts news?ws=alpha shell?ws=alpha"
  # warm, until the timed reads have just been made
  _v2_until usage '[.. | .who? // empty] | index("one@example.invalid") != null' || _v2_fail "usage never showed the account: $(_v2_get "$(_v2_url usage)")"
  _v2_until accounts '[.. | .default_pool? // empty] | index("one") != null' || _v2_fail "accounts never showed the pool: $(_v2_get "$(_v2_url accounts)")"
  assert_eq "$(_v2_get "$(_v2_url 'shell?ws=alpha')" | jq -c '[.box.sandboxes, .box.spend_usd]')" '[1,1.5]'
  # shellcheck disable=SC2086
  _v2_ask_for 3 $feeds
  local before q0; before="$(_v2_total_spawned)"; q0="$(_v2_spawned 'quota --json')"
  # shellcheck disable=SC2086
  _v2_ask_for 4 $feeds
  [ "$(_v2_total_spawned)" = "$before" ] || _v2_fail "with nothing changed the feeds started: $(tail -n +$((before + 1)) "$CEL_SPAWN_LOG" | awk '{print $2, $3, $4}' | sort | uniq -c)"
  # the shell's files move: its next answer has them, and still starts nothing
  printf '{"state":"started"}' > "$sb/receipts/sb-2.json"
  printf '{"month":"%s","usd":2}\n' "$month" >> "$sb/spend.jsonl"
  assert_eq "$(_v2_get "$(_v2_url 'shell?ws=alpha')" | jq -c '[.box.sandboxes, .box.spend_usd]')" '[2,3.5]'
  printf '{"state":"destroyed"}' > "$sb/receipts/sb-1.json"
  assert_eq "$(_v2_get "$(_v2_url 'shell?ws=alpha')" | jq -c '.box.sandboxes')" 1
  # news: a routine notice arrives in the inbox and shows
  printf '{"id":"1000000000000000021","ts":"%s","kind":"decision","routine":true,"to":"owner","asker":"widget-orch","title":"Landed widget#7","options":[],"context":"A routine notice for the news list, long enough to be a valid card for the reader of the list, with nothing to decide and nothing that waits on it."}\n' "$(_v2_ago 5)" >> "$T/inbox/alpha.jsonl"
  _v2_until 'news?ws=alpha' '[.items[].text] | index("Landed widget#7") != null' || _v2_fail "a new notice did not reach the news: $(_v2_get "$(_v2_url 'news?ws=alpha')" | jq -c '[.items[].text]')"
  # the providers change: the timer's end picks it up
  _pools two; _quota two@example.invalid
  sleep 6
  _v2_until usage '[.. | .who? // empty] | index("two@example.invalid") != null' || _v2_fail "usage did not follow its source past the timer"
  _v2_until accounts '[.. | .default_pool? // empty] | index("two") != null' || _v2_fail "accounts did not follow its source past the timer"
  [ "$(_v2_spawned 'quota --json')" -gt "$q0" ] || _v2_fail "cel quota was not read again"
  rm -rf "$CEL_SPAWN_LOG" "$sb"
  _v2_down
}

# The shell opens the sandbox receipts and the spend ledger only when one of them moved.
test_shell_opens_its_files_only_when_one_moves() {
  local d; d="$(mktemp -d)"; mkdir -p "$d/cel/sandbox/receipts"
  printf '{"state":"started"}' > "$d/cel/sandbox/receipts/a.json"
  printf '{"month":"2026-12","usd":1}\n' > "$d/cel/sandbox/spend.jsonl"
  cat > "$d/t.mjs" <<'EOF'
import fs from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
const real = fs.readFileSync; let opened = 0;
fs.readFileSync = (p, ...a) => { if (String(p).includes('/cel/sandbox/')) opened += 1; return real(p, ...a); };
syncBuiltinESMExports();
const { createShell } = await import(`${process.env.CEL_ROOT}/tools/dash/shell.mjs`);
let now = new Date('2026-12-31T23:59:00Z');
const box = () => ({ host: 'h', load: { one: 0 }, cores: 1, memory: null, disk: null });
const shell = createShell({ v2: async (q, res) => { res.writeHead(500).end(''); }, now: () => now, box });
const ask = async () => {
  let body; const res = { writeHead() { return this; }, end(t) { body = t; } };
  const was = opened; await shell.handle({ method: 'GET', url: '/api/v2/shell' }, res);
  const b = JSON.parse(body).box; return `${b.sandboxes},${b.spend_usd},${opened - was}`;
};
const out = [await ask(), await ask()];
fs.appendFileSync(`${process.env.XDG_DATA_HOME}/cel/sandbox/spend.jsonl`, '{"month":"2026-12","usd":2}\n'); out.push(await ask());
fs.rmSync(`${process.env.XDG_DATA_HOME}/cel/sandbox/receipts/a.json`); out.push(await ask(), await ask());
now = new Date('2027-01-01T00:01:00Z'); out.push(await ask());
console.log(out.join(' '));
EOF
  # opened: both files, none, the ledger, none left to open, none, and the ledger again for a new month
  assert_eq "$(CEL_ROOT="$CEL_ROOT" XDG_DATA_HOME="$d" node "$d/t.mjs")" "1,1,2 1,1,0 1,3,1 0,3,0 0,3,0 0,0,1"
  rm -rf "$d"
}

# HOW A REPO IS READ IS ASKED AGAIN ONLY WHEN ITS FILES MOVE (b167, measured live: a shell per repo, every repo
# at once, every ten minutes, made one minute in ten cost 70 children). With the PR lists read again every
# second, the access read runs once per repo while the lists keep being read; when workspace.yaml moves, the
# next ask reads it again.
test_v2_a_repos_access_is_read_again_only_when_its_files_move() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REREAD_FLOOR_MS=200 CEL_DASH_REPO_TTL_MS=1000 CEL_DASH_FEED_TTL_MS=300
  _v2_boot || return 1
  local i
  # the stuck feed reads the open lists itself, kept only 300 ms here
  for i in $(seq 1 8); do _v2_get "$(_v2_url 'stuck?ws=alpha')" >/dev/null || true; sleep 0.5; done
  local a1 l1; a1="$(_v2_spawned 'ws_github_user')"; l1="$(_v2_spawned 'ws_gh')"
  [ "$a1" -ge 1 ] || _v2_fail "no access read ran: $(awk '{print $2, $3, $4}' "$CEL_SPAWN_LOG" | sort | uniq -c | head)"
  [ "$l1" -ge 2 ] || _v2_fail "the PR list was read $l1 times in 4 s with a 1 s lifetime"
  for i in $(seq 1 8); do _v2_get "$(_v2_url 'stuck?ws=alpha')" >/dev/null || true; sleep 0.5; done
  [ "$(_v2_spawned 'ws_github_user')" = "$a1" ] || _v2_fail "the access read ran again with no file moved: $a1 -> $(_v2_spawned 'ws_github_user')"
  [ "$(_v2_spawned 'ws_gh')" -gt "$l1" ] || _v2_fail "the PR list was not read again past its lifetime"
  sleep 0.3; touch "$T/alpha/workspace.yaml"
  for i in $(seq 1 8); do _v2_get "$(_v2_url 'stuck?ws=alpha')" >/dev/null || true; sleep 0.5; done
  [ "$(_v2_spawned 'ws_github_user')" -gt "$a1" ] || _v2_fail "a moved workspace.yaml did not make the access read run again"
  rm -f "$CEL_SPAWN_LOG"
  _v2_down
}

# A PR CHANGE RE-READS ITS OWN REPO'S LISTS, NOT EVERY REPO'S (b167, measured live: one PR landed by another
# product re-read every repo's lists in one minute, 63 children). A marker naming another repo reads nothing;
# one naming alpha/widget reads widget's list again; a bare marker (a cel that names no repo) still drops all.
test_v2_a_pr_change_re_reads_only_the_repo_it_names() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REPO_TTL_MS=3600000 CEL_DASH_FEED_TTL_MS=300
  _v2_boot || return 1
  local st="${XDG_STATE_HOME:-$HOME/.local/state}/cel" i n0 n1
  mkdir -p "$st/pr-changed.d"
  _ask() { for i in 1 2 3 4; do _v2_get "$(_v2_url 'stuck?ws=alpha')" >/dev/null || true; sleep 0.4; done; }
  _ask
  n0="$(_v2_spawned 'ws_gh')"
  [ "$n0" -ge 1 ] || _v2_fail "widget's open list was never read: $(awk '{print $2, $3, $4}' "$CEL_SPAWN_LOG" | sort | uniq -c | head)"
  sleep 0.1; touch "$st/pr-changed.d/elsewhere__gadget"; touch "$st/pr-changed"
  _ask
  [ "$(_v2_spawned 'ws_gh')" = "$n0" ] || _v2_fail "a PR change in another repo re-read widget's list: $n0 -> $(_v2_spawned 'ws_gh')"
  sleep 0.1; touch "$st/pr-changed.d/alpha__widget"; touch "$st/pr-changed"
  _ask
  n1="$(_v2_spawned 'ws_gh')"
  [ "$n1" -gt "$n0" ] || _v2_fail "a PR change in alpha/widget did not re-read its list"
  sleep 0.1; touch "$st/pr-changed"
  _ask
  [ "$(_v2_spawned 'ws_gh')" -gt "$n1" ] || _v2_fail "a marker naming no repo did not drop the lists"
  rm -f "$CEL_SPAWN_LOG"
  _v2_down
}

# THE PROBE MUST NOT BE MOVED BY THE READ IT GUARDS (b167 review). `cel backlog list` writes its cache by
# mktemp and mv into the product's folder, which moves that folder's mtime: a probe on the folder made every
# read look like a change, so the backlog was read again after each re-read floor, for ever.
test_v2_a_backlog_read_that_writes_its_cache_does_not_make_the_next_ask_read_again() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REREAD_FLOOR_MS=200
  _v2_boot || return 1
  local d="$T/alpha/.cel/products/widget"
  mkdir -p "$d"; : > "$d/backlog.yaml"
  cat >"$T/backlog" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/backlog.log"
tmp="\$(mktemp "$d/backlog.cache.json.tmp.XXXXXX")"; printf '{}' > "\$tmp"; mv -f "\$tmp" "$d/backlog.cache.json"
case "\$*" in
  *--done*|*--archived*) printf '[]' ;;
  *) printf '[{"id":"b1","product":"widget","title":"first item","status":"ready","rank":1}]' ;;
esac
EOS
  chmod +x "$T/backlog"
  local i; for i in 1 2 3; do _v2_get "$(_v2_url 'backlog?ws=alpha')" >/dev/null || true; sleep 1; done
  local before; before="$(_v2_spawned 'backlog list')"
  [ "$before" -gt 0 ] || _v2_fail "no backlog read was made at all"
  for i in 1 2 3 4 5 6; do _v2_get "$(_v2_url 'backlog?ws=alpha')" >/dev/null || true; sleep 1; done
  [ "$(_v2_spawned 'backlog list')" = "$before" ] || _v2_fail "the backlog was read again $(( $(_v2_spawned 'backlog list') - before )) times with no file edited: its own cache write moved the probe"
  # and a real edit of the working file is still picked up
  sleep 0.3; sed -i 's/first item/second item/' "$T/backlog"; printf 'x\n' >> "$d/backlog.yaml"
  assert_eq "$(_v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -r '[.items[].title] | join(",")')" "second item"
  rm -f "$CEL_SPAWN_LOG"
  _v2_down
}

# the dashboard asks for every status by name: one cel has and it does not ask for would drop those items from the page
test_v2_the_backlog_read_asks_for_every_status_cel_has() {
  local cel page
  cel="$(sed -n 's/^BACKLOG_STATUSES="\(.*\)"$/\1/p' "$CEL_ROOT/lib/backlog.sh")"
  page="$(sed -n "s/^  const BL_STATUSES = \[\(.*\)\];$/\1/p" "$CEL_ROOT/tools/dash/v2.mjs" | tr -d "',")"
  [ -n "$cel" ] || _v2_fail 'lib/backlog.sh names no statuses'
  assert_eq "$page" "$cel"
}

# Nothing a read of cel's own writes may be under a path the dashboard probes: run the real reads in a workspace
# that has a pipeline file, a run and a backlog, and see which paths moved.
test_v2_the_reads_the_probes_guard_write_nowhere_a_probe_looks() {
  _v2_boot || return 1
  local w="$T/alpha" run="$T/alpha/.cel/runs/widget/261208-090000-a1b2"
  mkdir -p "$w/.cel/pipelines" "$w/.cel/products/widget" "$run"
  printf 'pipeline: widget\nversion: 1\nsteps: []\n' > "$w/.cel/pipelines/widget.yaml"
  : > "$run/events.jsonl"
  printf 'items: []\n' > "$w/.cel/products/widget/backlog.yaml"
  local snap="find $w/.cel $T/inbox -printf '%p %T@ %s\n'" before after
  before="$(eval "$snap" | sort)"
  sleep 0.1
  ( cd "$w" && "$CEL_ROOT/bin/cel" pipeline validate --json >/dev/null 2>&1; "$CEL_ROOT/bin/cel" pipeline run list --latest 20 --json >/dev/null 2>&1
    "$CEL_ROOT/bin/cel" backlog list --all --status ready,accepted --json --workspace alpha >/dev/null 2>&1
    "$CEL_ROOT/bin/cel" backlog list --all --archived --json --workspace alpha >/dev/null 2>&1
    "$CEL_ROOT/bin/cel" decide list --json >/dev/null 2>&1; "$CEL_ROOT/bin/cel" decide list --json --deferred >/dev/null 2>&1 ) || true
  after="$(eval "$snap" | sort)"
  # what moved: paths whose line changed or that appeared; each must be the product folder's own cache (never probed)
  local moved; moved="$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | sed -n 's/^[<>] \([^ ]*\) .*/\1/p' | sort -u)"
  local p; while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$p" in
      "$w/.cel/products/widget"|"$w/.cel/products/widget/backlog.cache.json"*) ;;  # the product folder and its cache: never probed
      *) _v2_fail "a read of cel's wrote to $p, which a dashboard probe looks at" ;;
    esac
  done <<<"$moved"
  # and in a workspace with none of those folders yet, the one a probe watches in their place is left alone
  local b="$T/bundle"; mkdir -p "$b/.cel"
  local one two; one="$(stat -c '%Y.%y' "$b/.cel")"; sleep 0.1
  ( cd "$b" && "$CEL_ROOT/bin/cel" pipeline validate --json >/dev/null 2>&1; "$CEL_ROOT/bin/cel" pipeline run list --latest 20 --json >/dev/null 2>&1
    "$CEL_ROOT/bin/cel" backlog list --all --json --workspace bundle >/dev/null 2>&1 ) || true
  two="$(stat -c '%Y.%y' "$b/.cel")"
  [ "$one" = "$two" ] || _v2_fail "a read in a workspace with no products, runs or pipelines yet wrote into its .cel folder"
  _v2_down
}

# A CHANGE IS NEVER MISSED (b167 review): a file replaced by an mv keeps its older mtime, and a write just after a
# read began can have an mtime no later than the clock the read began at. Both are a different file, and the next ask
# reads it.
test_v2_a_file_replaced_with_an_older_mtime_is_still_a_change() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REREAD_FLOOR_MS=200
  _v2_boot || return 1
  _v2_backlog_fixture
  local d="$T/alpha/.cel/products/widget"
  mkdir -p "$d"; printf 'one\n' > "$d/backlog.yaml"
  local i; for i in 1 2 3; do _v2_get "$(_v2_url 'backlog?ws=alpha')" >/dev/null || true; sleep 1; done
  sed -i 's/first item/second item/' "$T/backlog"
  printf 'a longer file, from an older day\n' > "$T/older.yaml"; touch -d '2020-01-01' "$T/older.yaml"
  sleep 0.3; mv "$T/older.yaml" "$d/backlog.yaml"
  assert_eq "$(_v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -r '[.items[].title] | join(",")')" "second item"
  rm -f "$CEL_SPAWN_LOG"
  _v2_down
}

# THE CACHE'S PROBE IS A STAMP (b167 review): a read is made again whenever the stamp taken before the last read
# differs, whichever way the files moved; and a read that fails is not started again on every ask.
test_v2_cached_reads_again_on_a_different_stamp_and_holds_off_a_failed_read() {
  local out
  out="$(CEL_DASH_REREAD_FLOOR_MS=20 node --input-type=module -e "
import { createCached } from '$CEL_ROOT/tools/dash/cached.mjs';
const { cached } = createCached();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let stamp = 'a', calls = 0, fail = false;
const fn = async () => { calls++; return fail ? undefined : 'v' + calls; };
const ask = () => cached('k', 300000, fn, [], () => stamp);
const out = {};
out.first = await ask(); out.calls1 = calls;
await ask(); out.calls_unchanged = calls;
stamp = 'b'; await sleep(40);               // a different stamp, say an older file moved in: not an mtime past a clock
out.second = await ask(); out.calls2 = calls;
fail = true; stamp = 'c'; await sleep(40);
for (let i = 0; i < 8; i++) { await ask(); await sleep(30); }
out.calls_failing = calls - out.calls2;
console.log(JSON.stringify(out));
")"
  assert_eq "$(jq -c '[.first, .calls1, .calls_unchanged, .second, .calls2]' <<<"$out")" '["v1",1,1,"v2",2]'
  [ "$(jq -r .calls_failing <<<"$out")" -le 2 ] || { echo "a failing read was started $(jq -r .calls_failing <<<"$out") times in 8 asks"; return 1; }
}

# A CHANGE MADE INSIDE AN INNER READ'S FLOOR SHOWS ONCE THAT FLOOR HAS PASSED. The backlog feed is composed from
# backlogRead, a read with its own floor. The Activity feed (news) reads the same backlog again after a change, and that
# read's floor starts then; a second change, asked while that floor has not passed, must not be kept under the files' new
# stamp for the feed's five minutes: the ask once the floor has passed shows it.
_v2_titles() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -r '[.items[].title] | join(",")'; }
test_v2_a_backlog_change_inside_an_inner_read_floor_shows_once_the_floor_passes() {
  export CEL_DASH_REREAD_FLOOR_MS=2500
  _v2_boot || return 1
  _v2_backlog_fixture
  local d="$T/alpha/.cel/products/widget"
  mkdir -p "$d"; printf 'one\n' > "$d/backlog.yaml"
  _v2_get "$(_v2_url 'backlog?ws=alpha')" >/dev/null   # the list is read
  _v2_get "$(_v2_url 'backlog?ws=alpha')" >/dev/null   # its read is current for the files: the answer is kept
  assert_eq "$(_v2_titles)" "first item"
  sleep 2.6   # the feed's floor and the read's floor have both passed
  # a change, then the backlog is read again through news (the Activity feed composes the same backlog read): that
  # read's floor starts at that read
  printf 'two\n' >> "$d/backlog.yaml"; sed -i 's/first item/second item/' "$T/backlog"
  _v2_get "$(_v2_url 'news?ws=alpha')" >/dev/null || { echo "news failed"; _v2_down; return 1; }
  # a second change, asked inside that read's floor: the feed's floor has passed, the read's has not
  printf 'three\n' >> "$d/backlog.yaml"; sed -i 's/second item/third item/' "$T/backlog"
  _v2_titles >/dev/null
  sleep 2.6   # the read's floor has passed: this ask reads the list again
  assert_eq "$(_v2_titles)" "third item"
  _v2_down
}

# THE SAME FOR THE PIPELINE FILES: the pipelines feed and the runs feed compose from the one pipeline read of each workspace
# (pfiles), which has its own floor. A file added after another path (runs) read it is shown by the next pipelines ask once
# that floor has passed, not kept for five minutes under the new stamp.
_v2_pipelines_has() { _v2_get "$(_v2_url 'pipelines?ws=alpha')" | jq -e --arg n "$1" '[.products[] | select(.ws == "alpha" and .name == $n and (.pipeline == "valid" or .pipeline == "invalid"))] | length == 1' >/dev/null; }
_v2_runs_settled() { local i; for i in $(seq 1 40); do _v2_get "$(_v2_url 'runs?ws=alpha')" | jq -e '.loading == []' >/dev/null && return 0; sleep 0.25; done; return 1; }
test_v2_a_pipeline_change_inside_an_inner_read_floor_shows_once_the_floor_passes() {
  export CEL_DASH_REREAD_FLOOR_MS=2500
  _v2_boot || return 1
  local p="$T/alpha/.cel/pipelines"
  mkdir -p "$p"; printf 'pipeline: widget\nversion: 1\nsteps: []\n' > "$p/widget.yaml"
  _v2_get "$(_v2_url 'pipelines?ws=alpha')" >/dev/null   # the files are read
  _v2_get "$(_v2_url 'pipelines?ws=alpha')" >/dev/null   # and the read is current for them: the answer is kept
  _v2_pipelines_has widget || { echo "widget's pipeline was not read"; _v2_down; return 1; }
  sleep 2.6   # the feed's floor and the read's floor have both passed
  # a file added, then the runs are read: the workspace's one pipeline read is read again, and its floor starts then
  printf 'pipeline: gadget\nversion: 1\nsteps: []\n' > "$p/gadget.yaml"
  _v2_runs_settled || { echo "runs did not settle"; _v2_down; return 1; }
  # a second file, asked inside that read's floor
  printf 'pipeline: plain\nversion: 1\nsteps: []\n' > "$p/plain.yaml"
  _v2_get "$(_v2_url 'pipelines?ws=alpha')" >/dev/null
  sleep 2.6   # the read's floor has passed
  _v2_pipelines_has plain || { echo "plain's pipeline, added inside the read's floor, is not shown"; _v2_down; return 1; }
  _v2_down
}

# ---- keyed feeds: every change reaches the feed, a net catches what no file shows ----
# A HALT IS A CHANGE WITH NO EVENT: the engine writes or removes a run's halt.json without appending an event, so a run going
# halted, or running again, showed on the runs feed only once its record or the runs folder moved, up to five minutes later.
_v2_runs_fake() { # `cel pipeline run list`: a run whose halt.json is there is halted (run.rs status), else running
  cat >"$T/runlist" <<EOF
#!/usr/bin/env bash
for r in "$T"/alpha/.cel/runs/*/*/; do
  [ -d "\$r" ] || continue
  s=running; [ -f "\$r/halt.json" ] && s=halted
  printf '{"product":"%s","id":"%s","status":"%s","at":null,"cost_usd":0,"created_at":null,"updated_at":null,"input":{},"said":"","card":null}\n' "\$(basename "\$(dirname "\$r")")" "\$(basename "\$r")" "\$s"
done | jq -sc '.'
EOF
  chmod +x "$T/runlist"
}
_v2_run_status() { _v2_get "$(_v2_url 'runs?ws=alpha')" | jq -r '.runs[] | select(.id == "261208-090000-a1b2") | .status'; }
# A workspace edit reads exactly that YAML file once, not the registry and
# every other product. Repeated Home polls share one lane alias conversion.
test_v2_home_cost_workspace_and_alias_reads_follow_their_own_inputs() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REREAD_FLOOR_MS=100
  _V2_HOME_WORLD=1 _v2_boot || return 1
  local i y a
  for i in 1 2 3; do _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; sleep 1; done
  y="$(_v2_spawned ' yq ')"; a="$(_v2_spawned cel_alias_norm)"
  [ "$a" -gt 0 ] || _v2_fail 'expected actual alias reads'
  assert_eq "$y" 4  # registry + each workspace once, even on the cold read
  printf '\n# workspace edit\n' >> "$T/bundle/workspace.yaml"
  for i in 1 2; do _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; sleep 1; done
  assert_eq "$(_v2_spawned ' yq ')" "$((y + 1))"
  assert_eq "$(_v2_spawned cel_alias_norm)" "$a"
  _v2_down
}

# Run metadata and the list of runs have different sources, even though
# the same response includes both. Changing either must not re-read both.
test_v2_home_cost_runs_and_pipeline_metadata_refresh_independently() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REREAD_FLOOR_MS=100
  _v2_boot || return 1
  _v2_runs_fake
  local run="$T/alpha/.cel/runs/widget/261208-090000-a1b2" p="$T/alpha/.cel/pipelines" v r
  mkdir -p "$run" "$p"; : > "$run/events.jsonl"
  _v2_runs_settled || _v2_fail 'runs did not settle'
  _v2_get "$(_v2_url 'runs?ws=alpha')" >/dev/null
  v="$(_v2_spawned 'pipeline validate')"; r="$(_v2_spawned 'pipeline run')"
  sleep 0.2; printf 'pipeline: widget\n' > "$p/widget.yaml"
  assert_eq "$(_v2_get "$(_v2_url 'runs?ws=alpha')" | jq -r '.products[] | select(.name == "widget") | .pipeline')" invalid
  assert_eq "$(_v2_spawned 'pipeline run')" "$r"
  assert_eq "$(_v2_spawned 'pipeline validate')" "$((v + 1))"
  sleep 0.2; : > "$run/halt.json"
  assert_eq "$(_v2_run_status)" halted
  assert_eq "$(_v2_spawned 'pipeline run')" "$((r + 1))"
  assert_eq "$(_v2_spawned 'pipeline validate')" "$((v + 1))"
  _v2_down
}

test_v2_home_cost_validate_follows_workspace_and_shared_agents() {
  export CEL_DASH_REREAD_FLOOR_MS=100
  _v2_boot || return 1
  mkdir -p "$T/alpha/.cel/pipelines"
  printf 'pipeline: widget\n' > "$T/alpha/.cel/pipelines/widget.yaml"
  _v2_runs_settled || _v2_fail 'runs did not settle'
  assert_eq "$(_v2_get "$(_v2_url 'runs?ws=alpha')" | jq -r '.products[] | select(.name == "widget") | .pipeline')" invalid
  local v; v=$(grep -c '^pipeline validate ' "$T/cel.log")
  sleep 0.2; printf '\nproducts: [{name: added}]\n' >> "$T/alpha/workspace.yaml"
  _v2_get "$(_v2_url 'runs?ws=alpha')" >/dev/null
  assert_eq "$(grep -c '^pipeline validate ' "$T/cel.log")" "$((v + 1))"
  sleep 0.2; mkdir -p "$XDG_DATA_HOME/cel/shared"; printf 'agents: []\n' > "$XDG_DATA_HOME/cel/shared/agents.yaml"
  _v2_get "$(_v2_url 'runs?ws=alpha')" >/dev/null
  assert_eq "$(grep -c '^pipeline validate ' "$T/cel.log")" "$((v + 2))"
  _v2_down
}

test_v2_home_cost_running_round_ages_without_events() {
  local clock i active; clock=$(mktemp -d)
  # Advance the dashboard and CLI clocks together, leaving all run files alone.
  printf 'const now = Date.now; Date.now = () => now() + (require("node:fs").existsSync(__dirname + "/later") ? 301000 : 0);\n' > "$clock/clock.cjs"
  export NODE_OPTIONS="--require=$clock/clock.cjs"
  _v2_boot || return 1
  cat > "$T/runlist" <<EOF
#!/usr/bin/env bash
secs=1; [ ! -f "$clock/later" ] || secs=302
printf '[{"product":"widget","id":"261208-090000-a1b2","status":"running","steps":["running"],"active_secs":%s}]\n' "\$secs"
EOF
  chmod +x "$T/runlist"
  _v2_runs_settled || _v2_fail 'runs did not settle'
  assert_eq "$(_v2_get "$(_v2_url 'runs?ws=alpha')" | jq -r '.runs[0].active_secs')" 1
  : > "$clock/later"
  for i in {1..20}; do
    active=$(_v2_get "$(_v2_url 'runs?ws=alpha')" | jq -r '.runs[0].active_secs')
    [ "$active" != 302 ] || break
    sleep 0.1
  done
  assert_eq "$active" 302
  _v2_down
}

test_v2_a_run_halted_with_no_event_shows_on_the_next_ask_past_the_floor() {
  export CEL_DASH_REREAD_FLOOR_MS=200
  _v2_boot || return 1
  local run="$T/alpha/.cel/runs/widget/261208-090000-a1b2"
  mkdir -p "$run"; : > "$run/events.jsonl"
  _v2_runs_fake
  _v2_runs_settled || { echo "runs did not settle"; _v2_down; return 1; }
  _v2_get "$(_v2_url 'runs?ws=alpha')" >/dev/null   # kept: no file of the run has moved
  assert_eq "$(_v2_run_status)" "running"
  printf '{"at":"2026-12-08T09:00:00Z","ended":false}\n' > "$run/halt.json"   # the engine's halt: no event
  sleep 0.3
  assert_eq "$(_v2_run_status)" "halted"
  rm -f "$run/halt.json"; sleep 0.3   # resumed: the marker's removal is a change too
  assert_eq "$(_v2_run_status)" "running"
  _v2_down
}

# A RISK CARD'S UI LINE IS READ FROM THE CHECKPOINT RECORDS: the decisions feed composes each risk card's PR from
# the workspace's checkpoint records, so a record that adds the call's UI evidence shows on the next ask past the floor, with no
# inbox change.
_v2_call_ui() { # <pr> <ui files>: a checkpoint call on widget's PR, with that many UI files in it
  printf '{"kind":"call","id":"widget#%s@%s","at":"2026-12-08T09:00:00Z","repo":"widget","pr":%s,"head":"%s","base":"main","call":"block","title":"Settings page","summary":"","score":65,"floors":[],"points":[],"process":[],"signals":{"files":2,"changed_lines":40,"code_files":1,"ui_files":%s,"t2_cases":[],"case_evidence":{}},"mode":"record","rules":"r5","overlay":true}\n' \
    "$1" "$(printf '%040x' "$1")" "$1" "$(printf '%040x' "$1")" "$2"
}
_v2_risk_ui() { _v2_get "$(_v2_url 'decisions?ws=alpha')" | jq -c '[.items[] | select(.group_key == "checkpoint-labels:widget") | .prs[] | .ui]'; }
_v2_risk_ready() { _v2_get "$(_v2_url 'decisions?ws=alpha')" | jq -e '.loading == [] and ([.items[] | select(.group_key == "checkpoint-labels:widget")] | length) == 1' >/dev/null; }
test_v2_a_checkpoint_record_adding_a_risk_cards_ui_evidence_shows_on_the_next_ask_past_the_floor() {
  export CEL_DASH_REREAD_FLOOR_MS=200
  _v2_boot || return 1
  mkdir -p "$T/alpha/.cel/checkpoint"
  _v2_call_ui 8 0 > "$T/alpha/.cel/checkpoint/widget.jsonl"   # another PR's call: widget#9 has none yet
  printf '{"id":"1000000000000000031","ts":"%s","kind":"decision","to":"owner","asker":"checkpoint","group_key":"checkpoint-labels:widget","prs":[{"ref":"widget#9"}],"title":"Risk check: widget#9","options":[{"label":"Land","tradeoff":"ship it"},{"label":"Block","tradeoff":"hold it"}],"context":"The check let widget#9 through."}\n' "$(_v2_ago 600)" >> "$T/inbox/alpha.jsonl"
  _v2_wait_for 20 _v2_risk_ready || { echo "the risk card was not read"; _v2_down; return 1; }
  _v2_get "$(_v2_url 'decisions?ws=alpha')" >/dev/null   # kept: nothing has moved
  assert_eq "$(_v2_risk_ui)" "[null]"
  _v2_call_ui 9 2 >> "$T/alpha/.cel/checkpoint/widget.jsonl"; sleep 0.3
  assert_eq "$(_v2_risk_ui)" "[true]"
  _v2_down
}

# THE BACKLOG'S TITLES, WITHIN <asks> HALF-SECOND ASKS
_v2_titles_become() {
  local i; for i in $(seq 1 $(( $2 * 2 ))); do [ "$(_v2_titles)" = "$1" ] && return 0; sleep 0.5; done; return 1
}
# A BACKLOG WHOSE BACKEND IS NOT THE FILE ONE CHANGES NOTHING ON DISK: a tracker keeps its items elsewhere, so its
# workspace's files never move, and a keyed five-minute answer would show its change five minutes late. Such a backlog is read
# every backlog TTL (15 s, the default).
test_v2_a_backlog_on_a_tracker_is_read_every_backlog_ttl_not_keyed() {
  export CEL_DASH_REREAD_FLOOR_MS=200
  _v2_boot || return 1
  _v2_backlog_fixture
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\nproducts:\n  - name: widget\n    repos: [widget]\n    backlog: {backend: tracker}\n' > "$T/alpha/workspace.yaml"
  local d="$T/alpha/.cel/products/widget"
  mkdir -p "$d"; printf 'one\n' > "$d/backlog.yaml"
  sleep 0.5
  _v2_titles_become "first item" 20 || { echo "the tracker's backlog was not read"; _v2_down; return 1; }
  sed -i 's/first item/second item/' "$T/backlog"   # the tracker's item changes; no file of the workspace does
  sleep 16
  _v2_titles_become "second item" 10 || { echo "a tracker's change showed on no ask past the backlog TTL"; _v2_down; return 1; }
  _v2_down
}

# A FAILED BACKLOG READ IS HELD OFF, THEN READ AGAIN: a read that fails after the files changed is not made again
# for min(ttl, 60 s), as slow() holds a failed read off; once that hold has passed, the next ask reads again and the change shows.
test_v2_a_failed_backlog_read_after_a_change_is_read_again_once_its_hold_passes() {
  export CEL_DASH_REREAD_FLOOR_MS=200
  _v2_boot || return 1
  _v2_backlog_fixture
  local d="$T/alpha/.cel/products/widget"
  mkdir -p "$d"; printf 'one\n' > "$d/backlog.yaml"
  _v2_titles_become "first item" 20 || { echo "the backlog was not read"; _v2_down; return 1; }
  printf 'two\n' >> "$d/backlog.yaml"; sed -i 's/first item/second item/' "$T/backlog"; : > "$T/backlog-down"
  sleep 0.3
  assert_eq "$(_v2_titles)" "first item"   # this read fails: the last good list stands
  rm -f "$T/backlog-down"
  sleep 62   # past the hold: min(ttl, 60 s) of the 300 s file-keyed read
  _v2_titles_become "second item" 10 || { echo "a failed backlog read was not read again once its hold passed"; _v2_down; return 1; }
  _v2_down
}

# The room reads a lead's and a lane's conversation, not only an orchestrator's: the tail route answers for each (the
# roster it reads is `cel agent list --all --json`, every agent with a conversation).
test_v2_drive_tail_answers_for_a_lead_and_a_lane() {
  _v2_boot; _v2_drive_fixture
  cp "$SESS" "$T/sess/alpha-lead.jsonl"
  cp "$SESS" "$T/sess/alpha-lane.jsonl"
  local lead="$T/sess/alpha-lead.jsonl" lane="$T/sess/alpha-lane.jsonl" n code
  cat >"$T/bin/herdr" <<EOF4
#!/usr/bin/env bash
case "\$*" in
  "agent list") printf '%s\n' '{"result":{"agents":[{"name":"alpha-orch","agent":"omp","agent_status":"working","cwd":"$T/alpha","pane_id":"w1:p9","agent_session":{"kind":"path","value":"$SESS"}},{"name":"alpha-lead","agent":"omp","agent_status":"idle","cwd":"$T/alpha","pane_id":"w1:p10","agent_session":{"kind":"path","value":"$lead"}},{"name":"alpha-lane","agent":"omp","agent_status":"working","cwd":"$T/alpha","pane_id":"w1:p11","agent_session":{"kind":"path","value":"$lane"}}]}}' ;;
  "pane list") printf '%s\n' '{"result":{"panes":[]}}' ;;
  *) printf '%s\n' '{"result":{"agents":[],"workspaces":[],"panes":[]}}' ;;
esac
EOF4
  chmod +x "$T/bin/herdr"
  for n in alpha-lead alpha-lane; do
    code="$(curl -s -m 30 -o "$T/tail-$n.json" -w '%{http_code}' "$(_v2_url "drive/tail?orch=$n")")"
    assert_eq "$code" 200 || { _v2_down; return 1; }
    assert_eq "$(jq -r '.events | length > 0' "$T/tail-$n.json")" true || { _v2_down; return 1; }
  done
  _v2_down
}
