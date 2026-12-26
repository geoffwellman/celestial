# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/dash-v2-helpers.sh"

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

test_v2_stuck_fix_mails_the_owning_orchestrator() {
  _v2_boot
  assert_eq "$(_v2_act '{"action":"stuck.merge_conflict","target":"widget/ABC-3-clash","args":{"ws":"alpha"}}' -H "x-cel-csrf: $TOKEN")" "200"
  assert_contains "$(jq -r 'select(.to == "widget-orch") | .message' "$T/inbox/alpha.jsonl")" "ABC-3-clash"
  assert_eq "$(_v2_act '{"action":"stuck.bogus","target":"widget/x","args":{"ws":"alpha"}}' -H "x-cel-csrf: $TOKEN")" "400"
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

test_v2_home_joins_products_agents_prs_needs_and_usage() {
  _v2_boot
  printf '#!/usr/bin/env bash\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-orch\",\"agent\":\"omp\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"},{\"name\":\"stranger\",\"agent\":\"pi\",\"agent_status\":\"idle\",\"cwd\":\"/elsewhere\",\"pane_id\":\"w9:p1\"}],\"workspaces\":[]}}'" | _dash_stub herdr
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
  printf '#!/usr/bin/env bash\necho %s\n' "'{\"result\":{\"agents\":[{\"name\":\"widget-orch\",\"agent\":\"omp\",\"agent_status\":\"working\",\"cwd\":\"$T/alpha\",\"pane_id\":\"w0:p1\"},{\"name\":\"widget-lead\",\"role\":\"lead\",\"product\":\"widget\",\"agent\":\"omp\",\"agent_status\":\"idle\",\"cwd\":\"$T/alpha/.cel/leads/widget\",\"pane_id\":\"w0:p3\"},{\"name\":\"core\",\"role\":\"core\",\"agent\":\"pi\",\"agent_status\":\"idle\",\"cwd\":\"$T/core\",\"pane_id\":\"w0:p4\"},{\"name\":\"stranger\",\"agent\":\"pi\",\"agent_status\":\"idle\",\"cwd\":\"/elsewhere\",\"pane_id\":\"w9:p1\"}],\"workspaces\":[]}}'" | _dash_stub herdr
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

# A repo gh cannot list is named, never drawn as a repo with no PRs.
test_v2_home_names_a_repo_gh_cannot_list() {
  _v2_boot_failing_gh
  local h
  h="$(_v2_home 'ws=alpha')" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -c '.unavailable')" '["prs:widget"]'
  _v2_down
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
  printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "${GH_TOKEN:-none}" "$*" >> "%s/gh-token.log"\ncase "$*" in *alpha/widget*) echo "GraphQL: Could not resolve to a Repository" >&2; exit 1;; esac\nexec "%s/bin/gh.base" "$@"\n' "$T" "$T" | _dash_stub gh
  local f
  f="$(_v2_get "$(_v2_url 'fleet?ws=alpha')")"
  assert_eq "$(printf '%s' "$f" | jq -r '.unreadable[0].reason')" "no account with access: the box's gh login (no github.user declared) cannot read it"
  assert_eq "$(grep ' --repo alpha/widget' "$T/gh-token.log" | awk '{print $1}' | sort -u)" "none"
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

# Two sign-ins of one email (b256): omp's word on who runs on it names the email alone, so it is about both.
test_v2_usage_tags_both_sign_ins_of_a_shared_email() {
  _v2_boot; _v2_quota_fixture
  jq '(.subscriptions[] | select(.account == "ant-ana") | .label) = "ana@alpha.test (org aaaa1111)"
    | .subscriptions += [.subscriptions[] | select(.account == "ant-ana") | .account = "ant-two" | .label = "ana@alpha.test (org bbbb2222, max)"]
    | .gateway += ["claude|ana@alpha.test (org aaaa1111)", "claude|ana@alpha.test (org bbbb2222, max)"]' "$T/quota.json" > "$T/q" && mv "$T/q" "$T/quota.json"
  local u; u="$(_v2_get "$(_v2_url 'usage?ws=all')")"
  assert_eq "$(printf '%s' "$u" | jq -r '.groups[0].accounts[] | select(.who | startswith("ana@")) | .who + ": " + (.tags | join(","))')" \
    "ana@alpha.test (org aaaa1111): orch,workers
ana@alpha.test (org bbbb2222, max): orch,workers" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$u" | jq -r '.summary.orch.serving, .summary.orch.of' | paste -sd/)" "2/3"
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

# b267: an account whose newest read failed keeps the state cel gives it, and the card is told why the read failed and when
# one last worked - on the usage feed and on the Factory page's.
test_v2_usage_says_an_accounts_newest_read_failed() {
  _v2_boot; _v2_quota_fixture
  jq '.subscriptions[1].extra = {state: "enabled", reason: "", failed: {why: "it answered HTTP 503", since: "2026-01-02T03:10:00Z", read_at: "2026-01-02T03:04:05Z"}}' \
    "$T/quota.json" > "$T/q.json" && mv "$T/q.json" "$T/quota.json"
  local pick='.groups[0].accounts[] | select(.who == "ben@alpha.test") | [.state, .reason, .read_failed]' want
  want='["enabled","",{"why":"it answered HTTP 503","read_at":"2026-01-02T03:04:05.000Z"}]'
  local u; u="$(_v2_get "$(_v2_url usage)")"
  assert_eq "$(jq -c "$pick" <<<"$u")" "$want" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.groups[].accounts[] | select(has("read_failed")) | .who]' <<<"$u")" '["ben@alpha.test"]' || { _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url home)" | jq -c ".usage | $pick")" "$want" || { _v2_down; return 1; }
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
  # while a slow read runs, an answer can be the one held from before it: the newest line is in one soon after
  _v2_newest_in() { curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/state" | grep "widget 6" >/dev/null; }
  _v2_wait_for 20 _v2_newest_in || { echo "the last message never reached the state"; _v2_down; return 1; }
  _v2_down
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
    "'[{\"number\":1,\"title\":\"a\",\"url\":\"u\",\"headRefName\":\"x\",\"createdAt\":\"$b\",\"mergedAt\":\"$a\"},{\"number\":2,\"title\":\"b\",\"url\":\"u\",\"headRefName\":\"y\",\"createdAt\":\"$b\",\"mergedAt\":\"$b\"}]'" | _dash_stub gh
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
  _dash_stub gh <<'EOF2'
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
  printf '#!/usr/bin/env bash\necho "API rate limit exceeded" >&2\nexit 1\n' | _dash_stub gh
  sleep 1; kill -USR2 "$DASH_PID"; sleep 0.3
  local m; m="$(_v2_get "$(_v2_url 'merges?days=14')")"
  assert_eq "$(printf '%s' "$m" | jq -c '.no_access')" '[]'
  assert_eq "$(printf '%s' "$m" | jq -c '.unavailable')" '["widget"]'
  _v2_down
}

# Teardown stops and joins the CLIs the server runs as children (cel quota,
# gh), so none is still writing under $T when the fixture is removed.
test_v2_teardown_stops_and_joins_a_child_the_server_spawned() {
  _v2_boot
  _dash_stub cel <<EOS
#!/usr/bin/env bash
if [ "\$1" = quota ]; then
  echo \$\$ > "$T/child.pid"
  sleep 30
  mkdir -p "$T/home/.cache/late" && : > "$T/home/.cache/late/x"
fi
exit 0
EOS
  curl -s -m 5 "$(_v2_url 'usage?ws=all')" >/dev/null 2>&1 &
  local i; for i in $(seq 1 50); do [ -s "$T/child.pid" ] && break; sleep 0.1; done
  [ -s "$T/child.pid" ] || { echo "the server never ran the child"; _v2_down; return 1; }
  local pid; pid="$(cat "$T/child.pid")"
  _v2_down
  wait 2>/dev/null || true
  if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null; echo "teardown left the server's child ($pid) running"; return 1; fi
}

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

# HOME'S FLEET AND AGENT RESOURCES ARE KEYED ON THE ROSTER (b221), not on a 30 s timer: with no receipt, mail or
# workspace file moved, neither is read again; a moved receipt or a new message reads them. `cel fleet` can answer a
# change with the document from before it (its own cache, refilled behind), so that one is read again until a newer one.
test_v2_homes_fleet_and_agent_resources_are_read_again_only_when_the_roster_moves() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs" CEL_DASH_REREAD_FLOOR_MS=200 CEL_DASH_HELD_STAMP_MS=700
  _v2_boot || return 1
  mv "$T/bin/cel" "$T/bin/cel.base"
  _dash_stub cel <<EOF
#!/usr/bin/env bash
case "\$*" in
  "fleet --json") cat "$T/fleet.json"; exit 0 ;;
  "agent list --json --resources") printf '%s\n' "\$*" >> "$T/cel.log"; printf '{"result":{"agents":[]}}'; exit 0 ;;
esac
exec "$T/bin/cel.base" "\$@"
EOF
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
# roster is read keeps the agents it had and says they are being read (an old list is never given as final); the change then
# shows.
test_v2_home_keeps_its_agents_while_a_changed_roster_is_read() {
  export CEL_DASH_REREAD_FLOOR_MS=200 CEL_DASH_SNAPSHOT_FAST_MS=300 CEL_DASH_HELD_STAMP_MS=700
  _v2_boot || return 1
  mkdir -p "$T/alpha/.cel/solo/widget/lane-ui" "$T/alpha/.cel/solo/widget/lane-api"
  _v2_rex widget-ui claude working "$T/alpha/.cel/solo/widget/lane-ui" "$T/alpha" solo
  _v2_until 'home?ws=alpha' '(.loading | index("agents") | not) and any(.agents[]; .name == "widget-ui")' || _v2_fail "Home never showed its agent: $(_v2_get "$(_v2_url 'home?ws=alpha')" | jq -c '[.loading, .agents]')"
  local i body shown=0 named=0
  # the roster is the real cel's, which asks this herdr: slower than the page's 300 ms wait
  mv "$T/bin/herdr" "$T/bin/herdr.base"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/slow.log"\nsleep 2\nexec "%s/bin/herdr.base" "$@"\n' "$T" "$T" | _dash_stub herdr
  _v2_rex widget-api claude working "$T/alpha/.cel/solo/widget/lane-api" "$T/alpha" solo
  for i in $(seq 1 120); do
    body="$(_v2_get "$(_v2_url 'home?ws=alpha')")"
    jq -e 'any(.agents[]; .name == "widget-ui")' <<<"$body" >/dev/null \
      || { _v2_fail "ask $i lost the agent while the roster was read again: $(jq -c '[.loading, [.agents[].name]]' <<<"$body")"; return 1; }
    jq -e '.loading | index("agents") != null' <<<"$body" >/dev/null && named=1
    jq -e 'any(.agents[]; .name == "widget-api")' <<<"$body" >/dev/null && { shown=1; break; }
    sleep 0.2
  done
  [ "$shown" = 1 ] || _v2_fail "the new agent never showed"
  [ "$named" = 1 ] || _v2_fail "the list from before was given as final while the roster was read"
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
  _v2_runs_settled || _v2_fail 'the changed pipeline did not settle'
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
