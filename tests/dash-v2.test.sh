# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/dash-v2-helpers.sh"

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

# b108: after a restart each screen's first content is its saved copy, at once: under 500 ms with every read held, marked
# (saved, as_of) and read live behind it. Home carries Agents and Product too; Inbox and Activity have their own copies.
test_v2_saved_home_answers_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen home all 'home?ws=all' '(.agents | type == "array") and (.loading | length > 0) and (.products | type == "array")'
}
test_v2_saved_inbox_answers_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen decisions all 'decisions?ws=all' '(.items | type) == "array" and .loading == ["decisions"]'
}
test_v2_saved_activity_answers_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen news all 'news?ws=all' '(.items | length > 0) and (.loading | length > 0)'
}
test_v2_saved_product_pipeline_answers_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen pipeline alpha.widget 'pipeline?ws=alpha&product=widget' '.product == "widget" and (.loading | index("pipeline") != null)'
}

# b272: the feeds of the six pages join the saved first paint: after a restart each is answered at once from its copy, marked
# (saved, as_of) and read live behind it, with what is still read named in `loading`. Shared agents and the gateway's accounts
# are one copy per box; the talk status is per workspace (its own route, /api/talk/status).
test_v2_saved_pulls_answers_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen pulls alpha 'pulls?ws=alpha' '(.prs | type) == "array" and (.loading | index("pulls") != null)'
}
test_v2_saved_runs_answers_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen runs alpha 'runs?ws=alpha' '(.runs | type) == "array" and (.loading | index("runs") != null)'
}
test_v2_saved_checkpoint_answers_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen checkpoint alpha 'checkpoint?ws=alpha' '(.calls | type) == "array" and (.loading | index("checkpoint") != null)'
}
test_v2_saved_shared_agents_answer_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen shared box 'shared' '(.agents | type) == "array" and (.loading | index("shared") != null)'
}
test_v2_saved_accounts_answer_at_once_after_a_restart_with_reads_held() {
  _v2_saved_screen accounts box 'accounts' '(.pools | type) == "array" and (.loading | index("usage") != null)'
}
test_v2_saved_talk_status_answers_at_once_after_a_restart_with_reads_held() {
  _v2_boot
  local url="http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha"
  _v2_get "$url" >/dev/null || { echo "no live talk status"; _v2_down; return 1; }
  _v2_wait_for 60 test -s "$(_v2_saved_file talk alpha)" || { echo "no saved talk copy"; _v2_down; return 1; }
  _v2_restart_held 5 || { echo "the server did not start again: $(tail -c 800 "$T/dash2.log" 2>/dev/null)"; _v2_down; return 1; }
  # the port is the restarted server's own: the URL is made after the restart
  url="http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha"
  local t0 t1 code
  t0="$(date +%s%N)"
  code="$(curl -s -m 20 -o "$T/last.json" -w '%{http_code}' "$url")"
  t1="$(date +%s%N)"
  [ "$code" = 200 ] || { echo "talk status after the restart: HTTP $code: $(head -c 300 "$T/last.json")"; _v2_unhold; _v2_down; return 1; }
  local ms=$(( (t1 - t0) / 1000000 ))
  [ "$ms" -lt 500 ] || { echo "talk status answered in $ms ms after a restart"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, (.as_of | type), (.loading | index("talk") != null), (.products | type)]' "$T/last.json")" '[true,"string",true,"array"]' || { _v2_down; return 1; }
  _v2_unhold; _v2_down
}
# A copy of a repo withheld since it was made names none of its PRs: not in the file it is served from, and not in the answer.
test_v2_saved_pulls_copy_names_no_withheld_repo_in_its_file_or_its_answer() {
  _v2_boot
  _v2_get "$(_v2_url 'pulls?ws=alpha')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready pulls alpha || { echo "no saved pulls copy"; _v2_down; return 1; }
  [ "$(jq '[.v.prs[] | select(.repo == "widget")] | length' "$(_v2_saved_file pulls alpha)")" -gt 0 ] || { echo "the copy holds no widget PR to withhold"; _v2_down; return 1; }
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n' > "$T/alpha/workspace.yaml"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'pulls?ws=alpha')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.prs[] | select(.repo == "widget")] | length)]' "$T/last.json")" '[true,0]' || { _v2_down; return 1; }
  _v2_wait_for 20 bash -c "curl -sf -m 20 '$(_v2_url 'pulls?ws=alpha')' >/dev/null; jq -e '[.v.prs[] | select(.repo == \"widget\")] | length == 0' '$(_v2_saved_file pulls alpha)' >/dev/null" \
    || { echo "the rewritten copy still holds the withheld repo's PRs"; _v2_down; return 1; }
  _v2_down
}
# A live read of the box's shared agents that fails after a copy says so, with the copy's time; the copy's agents stand.
test_v2_saved_shared_read_that_fails_after_a_copy_says_so_with_its_time() {
  _v2_boot
  _v2_get "$(_v2_url shared)" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready shared box || { echo "no saved shared copy"; _v2_down; return 1; }
  mv "$T/bin/cel" "$T/bin/cel.real"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "shared list" ]; then echo "cel shared: the box registry is unreadable" >&2; exit 1; fi\nexec "%s" "$@"\n' "$T/bin/cel.real" > "$T/bin/cel"; chmod +x "$T/bin/cel"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_wait_for 20 bash -c "curl -sf -m 20 '$(_v2_url shared)' | jq -e '(.error | type) == \"string\" and (.last_good_as_of | type) == \"string\" and (.agents | type) == \"array\"' >/dev/null" \
    || { echo "a failed shared read was not said with its time"; _v2_down; return 1; }
  _v2_down
}
# A COPY KEEPS NO SECRET (b272): a shared agent whose record carries a token and a session id is copied without them; the agent stays.
test_v2_saved_copy_keeps_no_secret_field() {
  _v2_boot
  mv "$T/bin/cel" "$T/bin/cel.real"
  cat > "$T/bin/cel" <<EOF
#!/usr/bin/env bash
if [ "\$1 \$2" = "shared list" ]; then printf '%s' '{"file":null,"agents":[{"name":"scout-1","status":"idle","token":"zebra-token-value","session_id":"zebra-session-value","access_token":"zebra-access-value","deep":[{"refreshToken":"zebra-refresh-value"}]}]}'; exit 0; fi
exec "$T/bin/cel.real" "\$@"
EOF
  chmod +x "$T/bin/cel"
  _v2_get "$(_v2_url shared)" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready shared box || { echo "no saved shared copy"; _v2_down; return 1; }
  grep -q 'scout-1' "$(_v2_saved_file shared box)" || { echo "the copy holds no agent"; _v2_down; return 1; }
  if grep -q 'zebra-' "$(_v2_saved_file shared box)"; then echo "the copy holds a secret: $(grep -o 'zebra-[a-z-]*' "$(_v2_saved_file shared box)" | tr '\n' ' ')"; _v2_down; return 1; fi
  _v2_down
}
# b272 (finish): the talk status is matched by its path, not by a prefix: another route that starts the same way is not the status.
test_v2_talk_status_is_matched_by_its_path_not_a_prefix() {
  _v2_boot
  local code
  code="$(curl -s -m 20 -o "$T/last.json" -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/talk/statusx?ws=alpha")"
  [ "$code" != 200 ] || { echo "a route that starts /api/talk/status was answered as the status: $(head -c 200 "$T/last.json")"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a sign-in's state is not a secret. An account whose sign-in is unknown keeps its state in the copy, so the page can
# say so rather than show a plain "Enabled".
test_v2_saved_accounts_copy_keeps_a_sign_in_state() {
  _v2_boot
  cat > "$T/pools" <<EOF
#!/usr/bin/env bash
printf '%s' '{"set":true,"ok":true,"applied":true,"accounts":[{"provider":"claude","id":"alpha1","org":"","email":"a@example.invalid","plan":"max","disabled":false,"usable":true,"pool":"work","sign_in":{"state":"unknown","read":null,"why":"the sign-in was not checked"}}],"workspaces":[],"pools":[{"name":"work","accounts":[{"id":"alpha1","org":"","usable":true}]}],"faults":[],"warnings":[]}'
EOF
  chmod +x "$T/pools"
  _v2_get "$(_v2_url accounts)" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready accounts box || { echo "no saved accounts copy"; _v2_down; return 1; }
  assert_eq "$(jq -c '.v.accounts[0].sign_in.state' "$(_v2_saved_file accounts box)")" '"unknown"' || { _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a copy's PR is given no pictures; its row says the pictures are still being read (visuals_copied), since the live list has them.
test_v2_saved_pulls_copy_says_its_pictures_are_still_being_read() {
  _v2_boot
  mkdir -p "$T/alpha/.cel/solo/widget/ABC-3-clash.shots/widget"; printf 'x' > "$T/alpha/.cel/solo/widget/ABC-3-clash.shots/widget/after.png"
  _v2_wait_for 20 bash -c "curl -sf -m 20 '$(_v2_url 'pulls?ws=alpha')' | jq -e '[.prs[] | select(.number == 9) | .visuals | length] == [1]' >/dev/null" \
    || { echo "the live list does not show PR 9's picture"; _v2_down; return 1; }
  _v2_saved_ready pulls alpha || { echo "no saved pulls copy"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.v.prs[] | select(.number == 9) | [(.visuals | length), .visuals_copied]]' "$(_v2_saved_file pulls alpha)")" '[[0,true]]' || { _v2_down; return 1; }
  _v2_down
}
# b272 (finish): while the usage is still read, the gateway is live: the accounts answer names only usage as the copy's, and is not a copy.
test_v2_saved_accounts_with_usage_still_read_are_live_for_the_gateway() {
  # the kept pools outlast the test, so only the read a saved copy is owed at once can bring the live ones
  export CEL_DASH_POOLS_TTL_MS=600000
  _v2_boot
  _v2_pools_fixture
  _v2_quota_fixture
  jq '. + {pools: [{name: "work", default: true, total: 1, usable: 1, state: "free", full: false, accounts: []}]}' "$T/quota.json" > "$T/q.json" && mv "$T/q.json" "$T/quota.json"
  _v2_get "$(_v2_url accounts)" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready accounts box || { echo "no saved accounts copy"; _v2_down; return 1; }
  _v2_wait_for 60 bash -c "jq -e '.v.usage != null' '$(_v2_saved_file accounts box)' >/dev/null" || { echo "the copy has no usage to keep"; _v2_down; return 1; }
  mv "$T/bin/cel" "$T/bin/cel.real"
  printf '#!/usr/bin/env bash\nif [ "$1" = quota ]; then sleep 60; fi\nexec "%s" "$@"\n' "$T/bin/cel.real" > "$T/bin/cel"; chmod +x "$T/bin/cel"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url accounts)" >/dev/null || { _v2_down; return 1; }
  _v2_wait_for 20 bash -c "curl -sf -m 20 '$(_v2_url accounts)' | jq -e '(.saved != true) and (.from_copy == [\"usage\"]) and (.usage != null) and ((.pools | length) == 1) and (.loading | index(\"usage\") != null)' >/dev/null" \
    || { echo "usage still read after a restart: $(_v2_get "$(_v2_url accounts)" | jq -c '{saved, from_copy, loading, unavailable, usage: (.usage != null), pools: ((.pools // []) | length)}') asked: $(grep -c '^quota' "$T/cel.log")"; tail -c 900 "$T/dash2.log"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): the gateway's pools served from the saved copy after a restart are named as the copy's, with its time, until the box is read again.
test_v2_saved_gateway_pools_are_named_as_the_copy_until_the_box_is_read_again() {
  _v2_boot
  _v2_pools_fixture
  _v2_get "$(_v2_url accounts)" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready accounts box || { echo "no saved accounts copy"; _v2_down; return 1; }
  mv "$T/bin/cel" "$T/bin/cel.real"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "gateway pools" ]; then sleep 8; fi\nexec "%s" "$@"\n' "$T/bin/cel.real" > "$T/bin/cel"; chmod +x "$T/bin/cel"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url accounts)" >/dev/null || { _v2_down; return 1; }
  sleep 2
  _v2_get "$(_v2_url accounts)" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, .from_copy, (.as_of | type), ((.pools // []) | length)]' "$T/last.json")" '[null,["gateway"],"string",1]' \
    || { echo "the gateway's pools were not named as the copy's: $(jq -c '{saved, from_copy, as_of, loading}' "$T/last.json")"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a shared read still under way after a restart is the copy's only until it lands: the first ask after it has landed is live.
test_v2_saved_shared_read_that_lands_after_a_copy_answers_live_at_the_next_ask() {
  _v2_boot
  _v2_get "$(_v2_url shared)" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready shared box || { echo "no saved shared copy"; _v2_down; return 1; }
  mv "$T/bin/cel" "$T/bin/cel.real"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "shared list" ]; then sleep 4; fi\nexec "%s" "$@"\n' "$T/bin/cel.real" > "$T/bin/cel"; chmod +x "$T/bin/cel"
  _v2_relaunch || { _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url shared)" | jq -c '[.saved, .loading]')" '[true,["shared"]]' || { _v2_down; return 1; }
  sleep 6
  assert_eq "$(_v2_get "$(_v2_url shared)" | jq -c '[.saved, .loading]')" '[null,[]]' || { echo "the first ask after the read landed was not live"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): the live feed watches the accounts, the shared agents and the talk status, so an open page is told when their answer is in.
test_v2_live_feed_watches_accounts_shared_agents_and_talk_status() {
  _v2_boot
  local hello
  hello="$(curl -sN -m 2 "http://127.0.0.1:$DASH_PORT/api/v2/live?w=/api/v2/accounts&w=/api/v2/shared&w=/api/v2/talk?ws=alpha" | head -c 400)"
  assert_contains "$hello" '"watching":3' || { echo "$hello"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a live shared read that lands behind a copy is said to the open page at once: its live feed sends the change.
test_v2_a_live_read_behind_a_copy_is_said_to_its_open_page_at_once() {
  _v2_boot
  _v2_get "$(_v2_url shared)" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready shared box || { echo "no saved shared copy"; _v2_down; return 1; }
  mv "$T/bin/cel" "$T/bin/cel.real"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "shared list" ]; then sleep 3; fi\nexec "%s" "$@"\n' "$T/bin/cel.real" > "$T/bin/cel"; chmod +x "$T/bin/cel"
  _v2_relaunch || { _v2_down; return 1; }
  curl -sN -m 12 "http://127.0.0.1:$DASH_PORT/api/v2/live?w=/api/v2/shared" > "$T/live.log" 2>/dev/null &
  _v2_get "$(_v2_url shared)" >/dev/null || { _v2_down; return 1; }
  _v2_wait_for 10 grep -q '^event: changed' "$T/live.log" || { echo "the open page was not told the live answer is in: $(head -c 300 "$T/live.log")"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a whole answer that failed is the answer for this process too: once the box has answered, a copy is not offered as
# being read again, and the failed answer does not replace the copy.
test_v2_saved_inbox_read_that_fails_after_a_copy_is_not_offered_as_reading_again() {
  _v2_boot
  _v2_get "$(_v2_url 'decisions?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready decisions all || { echo "no saved decisions copy"; _v2_down; return 1; }
  local items; items="$(jq '.v.items | length' "$(_v2_saved_file decisions all)")"
  # the dashboard runs its own checkout's bin/cel for the list, so the shell that runs it is what fails (as dash-live's does)
  printf '#!/bin/bash\ncase "$*" in *"/bin/cel decide list "*) echo asked >> "%s/decide.asked"; sleep 1; echo "cel decide: the inbox is unreadable" >&2; exit 1 ;; esac\nexec /bin/bash "$@"\n' "$T" > "$T/bin/bash"; chmod +x "$T/bin/bash"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'decisions?ws=all')" >/dev/null || { _v2_down; return 1; }
  sleep 5
  # a new read: the inbox file moved, so the failing list is read again
  touch "$T/inbox/alpha.jsonl"
  _v2_wait_for 30 /bin/bash -c "curl -sf -m 20 '$(_v2_url 'decisions?ws=all')' | jq -e '(.loading | length) == 0' >/dev/null" || { echo "the failing read never finished"; _v2_down; return 1; }
  [ -s "$T/decide.asked" ] || { echo "the list was never asked for, so nothing failed"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'decisions?ws=all')" | jq -c '[.saved, .loading, .unavailable, (.last_good_as_of | type)]')" '[true,[],["decisions"],"string"]' || { echo "a failed read was offered as being read again: $(_v2_get "$(_v2_url 'decisions?ws=all')" | jq -c '{saved, last_good_as_of, loading, unavailable, items: (if .items == null then null else (.items|length) end), as_of}')"; tail -c 1500 "$T/dash2.log"; _v2_down; return 1; }
  assert_eq "$(jq '.v.items | length' "$(_v2_saved_file decisions all)")" "$items" || { echo "the failed answer replaced the copy"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): the rail's Runs count is the copy's while the runs are read again, with the copy's age: not unknown.
test_v2_shell_runs_count_from_a_copy_carries_its_age() {
  _v2_boot
  _v2_get "$(_v2_url 'runs?ws=alpha')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready runs alpha || { echo "no saved runs copy"; _v2_down; return 1; }
  mv "$T/bin/cel" "$T/bin/cel.real"
  printf '#!/usr/bin/env bash\nif [ "$1 $2 $3" = "pipeline run list" ]; then sleep 3; fi\nexec "%s" "$@"\n' "$T/bin/cel.real" > "$T/bin/cel"; chmod +x "$T/bin/cel"
  _v2_relaunch || { _v2_down; return 1; }
  local sh; sh="$(_v2_get "http://127.0.0.1:$DASH_PORT/api/v2/shell?ws=alpha")" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[(.counts.runs | type), (.ages.runs | type)]' <<<"$sh")" '["number","number"]' || { echo "the rail: $(jq -c '{counts, ages, loading}' <<<"$sh")"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a copy of the runs names no run whose words name a withheld repo's PR: not in its file, and not in the answer.
test_v2_saved_runs_copy_names_no_withheld_repo_in_its_file_or_its_answer() {
  _v2_boot
  cat > "$T/runlist" <<EOF
#!/usr/bin/env bash
printf '%s' '[{"product":"widget","id":"261208-090000-a1b2","status":"running","said":"waiting on widget#9 to land","card":null,"input":{},"cost_usd":0,"created_at":null,"updated_at":null,"at":null},{"product":"widget","id":"261208-100000-c3d4","status":"running","said":"nothing to merge yet","card":null,"input":{},"cost_usd":0,"created_at":null,"updated_at":null,"at":null}]'
EOF
  chmod +x "$T/runlist"
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n' > "$T/alpha/workspace.yaml"
  _v2_get "$(_v2_url 'runs?ws=alpha')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready runs alpha || { echo "no saved runs copy"; _v2_down; return 1; }
  assert_eq "$(jq -c '[([.v.runs[] | select(.id == "261208-090000-a1b2")] | length), ([.v.runs[] | select(.id == "261208-100000-c3d4")] | length)]' "$(_v2_saved_file runs alpha)")" '[0,1]' || { echo "the copy holds the withheld run"; _v2_down; return 1; }
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'runs?ws=alpha')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.runs[] | select(.id == "261208-090000-a1b2")] | length)]' "$T/last.json")" '[true,0]' || { echo "the served copy holds the withheld run"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): of a voice's last check a copy keeps when it was made and whether it worked, never what the provider said.
test_v2_saved_talk_copy_keeps_a_voice_checks_outcome_and_not_the_providers_words() {
  _v2_boot
  mkdir -p "$T/state/talk"
  local voice; voice="$(_v2_get "http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha" | jq -r .provider)"
  [ -n "$voice" ] && [ "$voice" != null ] || { echo "the status names no voice"; _v2_down; return 1; }
  printf '{"at":"%s","provider":"%s","ok":true,"line":"zebra-line","setupComplete":true,"setupMs":310,"firstReplyMs":900,"reply":"zebra-reply","closeCode":1000,"closeReason":"zebra-reason"}' \
    "$(_v2_ago 60)" "$voice" > "$T/state/talk/check-$voice.json"
  _v2_wait_for 90 bash -c "curl -sf -m 20 'http://127.0.0.1:$DASH_PORT/api/talk/status?ws=alpha' >/dev/null; jq -e '.v.check.ok == true' '$(_v2_saved_file talk alpha)' >/dev/null 2>&1" \
    || { echo "the copy never held the check"; _v2_down; return 1; }
  assert_eq "$(jq -c '.v.check | [.ok, .setupMs, .closeCode]' "$(_v2_saved_file talk alpha)")" '[true,310,1000]' || { _v2_down; return 1; }
  if grep -q 'zebra-' "$(_v2_saved_file talk alpha)"; then echo "the copy holds the provider's words: $(grep -o 'zebra-[a-z]*' "$(_v2_saved_file talk alpha)" | sort -u | tr '\n' ' ')"; _v2_down; return 1; fi
  _v2_down
}
# A PART THAT FAILS AFTER A RESTART (b272, review): the list names it and has none of its rows, so it gives no "last good answer"
# time over them. The copy held the rows, and the live answer has settled the screen.
test_v2_saved_pulls_repo_that_fails_after_a_copy_is_unread_with_no_last_good_time() {
  _v2_boot
  _v2_get "$(_v2_url 'pulls?ws=alpha')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready pulls alpha || { echo "no saved pulls copy"; _v2_down; return 1; }
  [ "$(jq '.v.prs | length' "$(_v2_saved_file pulls alpha)")" -gt 0 ] || { echo "the copy holds no PR"; _v2_down; return 1; }
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_failed_now() { _v2_get "$(_v2_url 'pulls?ws=alpha')" > "$T/last.json" && jq -e '(.saved != true) and (.loading == []) and ([.unavailable[] | select(startswith("prs"))] | length > 0)' "$T/last.json" >/dev/null; }
  _v2_wait_for 40 _v2_failed_now || { echo "the failed list was not named: $(jq -c '{saved, loading, unavailable}' "$T/last.json")"; _v2_down; return 1; }
  assert_eq "$(jq -c '[(.prs | length), .last_good_as_of, (.from_copy // [])]' "$T/last.json")" '[0,null,[]]' || { _v2_down; return 1; }
  _v2_down
}

test_v2_saved_runs_workspace_that_fails_after_a_copy_is_unread_with_no_last_good_time() {
  _v2_boot
  printf '#!/usr/bin/env bash\nprintf %%s '"'"'[{"product":"widget","id":"261208-090000-a1b2","status":"running","said":"","card":null,"input":{},"cost_usd":0,"created_at":null,"updated_at":null,"at":null}]'"'"'\n' > "$T/runlist"; chmod +x "$T/runlist"
  _v2_get "$(_v2_url 'runs?ws=alpha')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready runs alpha || { echo "no saved runs copy"; _v2_down; return 1; }
  assert_eq "$(jq '.v.runs | length' "$(_v2_saved_file runs alpha)")" 1 || { echo "the copy holds no run"; _v2_down; return 1; }
  printf '#!/usr/bin/env bash\necho "cel pipeline: the runs are unreadable" >&2\nexit 1\n' > "$T/runlist"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_failed_now() { _v2_get "$(_v2_url 'runs?ws=alpha')" > "$T/last.json" && jq -e '(.saved != true) and (.unavailable == ["runs:alpha"])' "$T/last.json" >/dev/null; }
  _v2_wait_for 40 _v2_failed_now || { echo "the failed list was not named: $(jq -c '{saved, loading, unavailable}' "$T/last.json")"; _v2_down; return 1; }
  assert_eq "$(jq -c '[(.runs | length), .last_good_as_of, (.from_copy // [])]' "$T/last.json")" '[0,null,[]]' || { _v2_down; return 1; }
  _v2_down
}

# the accounts have two parts: with no usage nothing of a copy is shown, and no time is given; pools still from the copy after the
# gateway failed are shown with their own time
test_v2_saved_accounts_give_a_last_good_time_only_for_pools_they_show() {
  local part
  for part in quota 'gateway pools'; do
    _v2_boot
    _v2_pools_fixture
    _v2_quota_fixture
    _v2_get "$(_v2_url accounts)" >/dev/null || { _v2_down; return 1; }
    _v2_saved_ready accounts box || { echo "no saved accounts copy"; _v2_down; return 1; }
    mv "$T/bin/cel" "$T/bin/cel.real"
    printf '#!/usr/bin/env bash\ncase "$1 $2" in "%s"*) echo "cel: no answer" >&2; exit 1 ;; esac\nexec "%s" "$@"\n' "$part" "$T/bin/cel.real" > "$T/bin/cel"; chmod +x "$T/bin/cel"
    _v2_relaunch || { _v2_down; return 1; }
    local want=usage; [ "$part" = quota ] || want=gateway
    _v2_failed_now() { _v2_get "$(_v2_url accounts)" > "$T/last.json" && jq -e --arg w "$want" '(.saved != true) and (.loading == []) and (.unavailable | index($w) != null)' "$T/last.json" >/dev/null; }
    _v2_wait_for 40 _v2_failed_now || { echo "the failed $want was not named: $(jq -c '{saved, loading, unavailable, from_copy}' "$T/last.json")"; _v2_down; return 1; }
    if [ "$want" = usage ]; then
      assert_eq "$(jq -c '[(.pools | length), .usage, .last_good_as_of]' "$T/last.json")" '[1,null,null]' || { echo "with no usage"; _v2_down; return 1; }
    else
      assert_eq "$(jq -c '[(.pools | length), .from_copy, (.last_good_as_of == .as_of), (.as_of | type)]' "$T/last.json")" '[1,["gateway"],true,"string"]' || { echo "with no gateway"; _v2_down; return 1; }
    fi
    _v2_down
  done
}

# a workspace whose runs are in and being read once more is live: the copy's older run is not put back beside them
test_v2_saved_runs_read_live_and_read_again_take_nothing_from_the_copy() {
  export CEL_DASH_REREAD_FLOOR_MS=200
  _v2_boot
  cat > "$T/runlist" <<EOF
#!/usr/bin/env bash
w="\$(basename "\$PWD")"; id="261208-090000-\$w"
if [ -f "$T/after" ]; then
  [ "\$w" != bundle ] || sleep 60
  if [ "\$w" = alpha ]; then [ ! -f "$T/once" ] || sleep 60; touch "$T/once"; id="261208-100000-\$w"; fi
fi
printf '[{"product":"widget","id":"%s","status":"running","said":"","card":null,"input":{},"cost_usd":0,"created_at":null,"updated_at":null,"at":null}]' "\$id"
EOF
  chmod +x "$T/runlist"
  _v2_get "$(_v2_url 'runs?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready runs all || { echo "no saved runs copy"; _v2_down; return 1; }
  touch "$T/after"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_live_now() { _v2_get "$(_v2_url 'runs?ws=all')" > "$T/last.json" && jq -e '(.saved != true) and ([.runs[] | select(.id == "261208-100000-alpha")] | length == 1)' "$T/last.json" >/dev/null; }
  _v2_wait_for 12 _v2_live_now || { echo "alpha's runs were not live: $(jq -c '{saved, loading, ids: [.runs[].id]}' "$T/last.json")"; _v2_down; return 1; }
  # a run of alpha's moves, so its list is read again, slowly this time: what stands is the list just read
  mkdir -p "$T/alpha/.cel/runs/widget/261208-100000-alpha"; echo '{}' > "$T/alpha/.cel/runs/widget/261208-100000-alpha/events.jsonl"
  _v2_again_now() { _v2_live_now && jq -e '.loading | index("runs:alpha") != null' "$T/last.json" >/dev/null; }
  _v2_wait_for 12 _v2_again_now || { echo "alpha's runs were not read again: $(jq -c '{saved, loading, from_copy, ids: [.runs[].id]}' "$T/last.json")"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.from_copy, ([.runs[] | select(.ws == "alpha").id])]' "$T/last.json")" '[["runs:bundle"],["261208-100000-alpha"]]' || { _v2_down; return 1; }
  _v2_down
}

# b272 (finish): one workspace whose runs are slow to read holds back only itself: the other's are live at once, and the slow
# one's stand from the copy, named with its time, until they are in.
test_v2_saved_runs_of_a_slow_workspace_alone_come_from_the_copy() {
  _v2_boot
  # each workspace's list, read in its own folder: a run named for it, whose status is the file's word now
  printf 'running' > "$T/runword"
  cat > "$T/runlist" <<EOF
#!/usr/bin/env bash
w="\$(basename "\$PWD")"
[ "\$w" = bundle ] && [ -f "$T/slow" ] && sleep 40
printf '[{"product":"widget","id":"261208-090000-%s","status":"%s","said":"","card":null,"input":{},"cost_usd":0,"created_at":null,"updated_at":null,"at":null}]' "\$w" "\$(cat "$T/runword")"
EOF
  chmod +x "$T/runlist"
  _v2_get "$(_v2_url 'runs?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready runs all || { echo "no saved runs copy"; _v2_down; return 1; }
  printf 'done' > "$T/runword"; touch "$T/slow"
  _v2_relaunch || { _v2_down; return 1; }
  local want='[["runs:bundle"],["runs:bundle"],"string","done","running"]' got
  _v2_runs_now() { got="$(_v2_get "$(_v2_url 'runs?ws=all')" | jq -c '[.loading, .from_copy, (.as_of | type), ([.runs[] | select(.id | endswith("-alpha")).status][0]), ([.runs[] | select(.id | endswith("-bundle")).status][0])]')"; [ "$got" = "$want" ]; }
  _v2_wait_for 12 _v2_runs_now || { echo "with one workspace slow: $got"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a copy of the risk checkpoint names no withheld repo's PR: not in its file, and not in the answer. Its rows hold no
# reasons (b273), so a call whose reason names one is listed, and only its own part, read live, says why.
test_v2_saved_checkpoint_copy_names_no_withheld_repo_in_its_file_or_its_answer() {
  _v2_boot
  # widget is withheld. Its own call (9) is in no answer; a call of gadget's with a reason that names widget's PR (4) is listed,
  # its reason with its evidence alone
  mkdir -p "$T/alpha/.cel/checkpoint"
  local gadget='s/"id":"widget/"id":"gadget/;s/"repo":"widget"/"repo":"gadget"/'
  { _v2_call_ui 9 2; _v2_call_ui 4 2 | sed "$gadget"';s/"process":\[\]/"process":[],"reasons":["follows widget#9"]/'; _v2_call_ui 5 2 | sed "$gadget"; } > "$T/alpha/.cel/checkpoint/widget.jsonl"
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n  - name: gadget\n    url: git@github.com:alpha/gadget.git\n' > "$T/alpha/workspace.yaml"
  # a slow first read answers that it is still loading, with no calls: the live answer is the one after it
  _v2_checkpoint_live() { _v2_get "$(_v2_url 'checkpoint?ws=alpha')" > "$T/live.json" && jq -e '.loading == [] and .saved != true' "$T/live.json" >/dev/null; }
  _v2_wait_for 20 _v2_checkpoint_live || { echo "the checkpoint was still loading"; cat "$T/live.json"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.calls[].pr] | sort' "$T/live.json")" '[4,5]' || { echo "the live answer's calls"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'checkpoint/call?ws=alpha&pr=gadget%234')" | jq -c .call.evidence.reasons)" '["follows widget#9"]' || { echo "the live call's reasons"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'checkpoint/call?ws=alpha&pr=widget%239')" | jq -c .call)" 'null' || { echo "the withheld call was served"; _v2_down; return 1; }
  _v2_saved_ready checkpoint alpha || { echo "no saved checkpoint copy"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.v.calls[].pr] | sort' "$(_v2_saved_file checkpoint alpha)")" '[4,5]' || { echo "the copy's calls"; _v2_down; return 1; }
  ! grep -q 'widget#9' "$(_v2_saved_file checkpoint alpha)" || { echo "the copy names the withheld repo's PR"; _v2_down; return 1; }
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'checkpoint?ws=alpha')" > "$T/last.json" || { _v2_down; return 1; }
  ! grep -q 'widget#9' "$T/last.json" || { echo "the served copy names the withheld repo's PR"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.calls[].pr] | sort)]' "$T/last.json")" '[true,[4,5]]' || { echo "the served copy's calls"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a copy of the shared agents leaves out an agent whose words name a withheld repo's PR, in its file and its answer.
test_v2_saved_shared_copy_names_no_withheld_repo_in_its_file_or_its_answer() {
  _v2_boot
  mv "$T/bin/cel" "$T/bin/cel.real"
  cat > "$T/bin/cel" <<EOF
#!/usr/bin/env bash
if [ "\$1 \$2" = "shared list" ]; then printf '%s' '{"file":null,"agents":[{"name":"scout-1","kind":"reviewer","state":"idle","focus":"reviewing widget#9"},{"name":"scout-2","kind":"reviewer","state":"idle","focus":"reviewing gadget docs"}]}'; exit 0; fi
exec "$T/bin/cel.real" "\$@"
EOF
  chmod +x "$T/bin/cel"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url shared)" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready shared box || { echo "no saved shared copy"; _v2_down; return 1; }
  [ "$(jq '[.v.agents[] | select(.name == "scout-1")] | length' "$(_v2_saved_file shared box)")" = 1 ] || { echo "the copy holds no agent naming PR 9"; _v2_down; return 1; }
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n' > "$T/alpha/workspace.yaml"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url shared)" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.agents[] | .name] | sort)]' "$T/last.json")" '[true,["scout-2"]]' || { _v2_down; return 1; }
  _v2_wait_for 20 bash -c "curl -sf -m 20 '$(_v2_url shared)' >/dev/null; jq -e '[.v.agents[] | .name] == [\"scout-2\"]' '$(_v2_saved_file shared box)' >/dev/null" \
    || { echo "the rewritten copy still holds the withheld agent"; _v2_down; return 1; }
  _v2_down
}
# b272 (finish): a copy of the talk status names no talk whose words name a withheld repo's PR: not in its file, and not in the answer.
test_v2_saved_talk_copy_names_no_withheld_repo_in_its_file_or_its_answer() {
  _v2_boot
  mkdir -p "$T/state/talk/sessions"
  printf '{"id":"abcdef01","ws":"alpha","product":"widget","at":"%s","who":"owner","to":"lead","ended":"%s","unended":false,"minutes":1,"drafts":[{"title":"Land widget#9 once it is green","why":"owner asked"}],"lines":[],"file":null,"sent":null,"runs":[]}\n' "$(_v2_ago 600)" "$(_v2_ago 500)" > "$T/state/talk/sessions/abcdef01.json"
  _v2_get "$(_v2_url 'talk?ws=alpha')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready talk alpha || { echo "no saved talk copy"; _v2_down; return 1; }
  [ "$(jq '[.v.products[].talks[] | select(.id == "abcdef01")] | length' "$(_v2_saved_file talk alpha)")" = 1 ] || { echo "the copy holds no talk naming PR 9"; _v2_down; return 1; }
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n' > "$T/alpha/workspace.yaml"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'talk?ws=alpha')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.products[].talks[] | select(.id == "abcdef01")] | length)]' "$T/last.json")" '[true,0]' || { _v2_down; return 1; }
  _v2_wait_for 20 bash -c "curl -sf -m 20 '$(_v2_url 'talk?ws=alpha')' >/dev/null; jq -e '[.v.products[].talks[] | select(.id == \"abcdef01\")] | length == 0' '$(_v2_saved_file talk alpha)' >/dev/null" \
    || { echo "the rewritten copy still holds the withheld talk"; _v2_down; return 1; }
  _v2_down
}
# With no saved copy the page is told it is reading, and the parts already in are shown: never a blank answer waiting on the slowest.
test_v2_without_a_saved_copy_home_says_it_is_reading_and_shows_the_parts_in() {
  _v2_boot
  _v2_hold 5
  local ms; ms="$(_v2_timed "$(_v2_url 'home?ws=all')")" || { _v2_down; return 1; }
  [ "$ms" -lt 2500 ] || { echo "home with no copy took $ms ms"; _v2_down; return 1; }
  assert_eq "$(jq -c '[(.saved // false), (.loading | length > 0), (.workspaces | length > 0)]' "$T/last.json")" '[false,true,true]' || { _v2_down; return 1; }
  _v2_unhold; _v2_down
}

# A risk card's PR comes from the open list as last read. With every live read held, and what was composed from the reads let
# go of (as each change does), the Inbox still answers at once: it waits out no part of a Home it does not show (b108). The
# call names no branch, so its builder's picture is found by the branch on that list alone.
test_v2_inbox_with_a_risk_card_waits_for_nothing_it_does_not_show() {
  export CEL_DASH_SNAPSHOT_FAST_MS=4000
  _v2_boot || return 1
  mkdir -p "$T/alpha/.cel/checkpoint"; _v2_call_ui 9 2 > "$T/alpha/.cel/checkpoint/widget.jsonl"
  mkdir -p "$T/alpha/.cel/solo/widget/ABC-3-clash.shots/widget"; printf 'x' > "$T/alpha/.cel/solo/widget/ABC-3-clash.shots/widget/after.png"
  printf '{"id":"1000000000000000041","ts":"%s","kind":"decision","to":"owner","asker":"checkpoint","group_key":"checkpoint-labels:widget","prs":[{"ref":"widget#9"}],"title":"Risk check: widget#9","options":[{"label":"Land","tradeoff":"ship it"},{"label":"Block","tradeoff":"hold it"}],"context":"The check let widget#9 through."}\n' "$(_v2_ago 600)" >> "$T/inbox/alpha.jsonl"
  local pr='[.items[] | select(.group_key == "checkpoint-labels:widget") | .prs[] | [.ui, [(.visuals // [])[].name]]]' ms
  _v2_until 'decisions?ws=alpha' ".loading == [] and $pr == [[true, [\"after.png\"]]]" || { echo "the risk card was not read"; _v2_down; return 1; }
  _v2_hold 12; kill -USR2 "$DASH_PID"; sleep 0.3
  ms="$(_v2_timed "$(_v2_url 'decisions?ws=alpha')")" || { echo "no answer"; _v2_down; return 1; }
  [ "$ms" -lt 2500 ] || { echo "the Inbox took $ms ms with a list to show"; _v2_down; return 1; }
  assert_eq "$(jq -c "$pr" "$T/last.json")" '[[true,["after.png"]]]' || { _v2_down; return 1; }
  _v2_unhold; _v2_down
}

# A PR LIST THAT COMES IN AFTER THE PAGE'S WAIT (b264). Until then the risk card says its PR is still being read. Once the list
# is in, the page's next look shows the picture found by it: the answer made without it was not kept. The one made with it is,
# so the same list composes nothing again (`at` is when the answer was made).
test_v2_a_pr_list_that_comes_late_shows_on_a_risk_card_at_the_next_look() {
  _v2_boot || return 1
  mkdir -p "$T/alpha/.cel/checkpoint"; _v2_call_ui 9 2 > "$T/alpha/.cel/checkpoint/widget.jsonl"
  mkdir -p "$T/alpha/.cel/solo/widget/ABC-3-clash.shots/widget"; printf 'x' > "$T/alpha/.cel/solo/widget/ABC-3-clash.shots/widget/after.png"
  printf '{"id":"1000000000000000051","ts":"%s","kind":"decision","to":"owner","asker":"checkpoint","group_key":"checkpoint-labels:widget","prs":[{"ref":"widget#9"}],"title":"Risk check: widget#9","options":[{"label":"Land","tradeoff":"ship it"},{"label":"Block","tradeoff":"hold it"}],"context":"The check let widget#9 through."}\n' "$(_v2_ago 600)" >> "$T/inbox/alpha.jsonl"
  local pr='[.items[]? | select(.group_key == "checkpoint-labels:widget") | .prs[] | [.reading, [(.visuals // [])[].name]]]' i ats=""
  # nothing is held from before a restart
  _v2_restart_held 6 || { _v2_down; return 1; }
  _v2_until 'decisions?ws=alpha' "$pr | length == 1" || { echo "no risk card while the list was read"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'decisions?ws=alpha')" | jq -c "$pr")" '[[true,[]]]' || { _v2_down; return 1; }
  _v2_unhold
  _v2_until 'decisions?ws=alpha' "$pr == [[false, [\"after.png\"]]]" || { echo "the list came in and the card did not show it: $(_v2_get "$(_v2_url 'decisions?ws=alpha')" | jq -c "$pr")"; _v2_down; return 1; }
  for i in 1 2 3; do ats+="$(_v2_get "$(_v2_url 'decisions?ws=alpha')" | jq -r .at)"$'\n'; sleep 1; done
  assert_eq "$(printf '%s' "$ats" | sort -u | wc -l | tr -d ' ')" 1 || { _v2_down; return 1; }
  _v2_down
}

# A card answered while the dashboard was down: the copy still shows it, as the last good answer, but the server re-reads
# the card live and refuses an answer to it, records nothing, and the live list drops it.
test_v2_saved_card_answered_while_down_is_refused_by_the_server() {
  _v2_boot
  local id; id="$(CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "The widget style is needed before the beta build can ship. Option one, flat, ships today with a known gap in the hover state and costs nothing more. Option two, glossy, waits a day for the new shading and breaks nothing. I recommend option two because the beta build is public; if nobody answers, the build waits on the default." --title "pick a style" --option "flat::quick" --option "glossy::pretty" --recommend 2 2>/dev/null)"
  [ -n "$id" ] || { echo "no card made"; _v2_down; return 1; }
  _v2_saved_ready decisions all || { echo "no saved decisions copy"; _v2_down; return 1; }
  # answered by cel while the dashboard is down
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$id" --option 2 --by owner >/dev/null 2>&1 || { echo "cel did not answer the card"; _v2_down; return 1; }
  _v2_restart_held 5 || { _v2_down; return 1; }
  local ms; ms="$(_v2_timed "$(_v2_url 'decisions?ws=all')")" || { echo "decisions did not answer after the restart"; _v2_down; return 1; }
  [ "$ms" -lt 500 ] || { echo "decisions answered in $ms ms"; _v2_down; return 1; }
  assert_eq "$(jq -c --arg id "$id" '[.saved, ([.items[].id] | index($id) != null)]' "$T/last.json")" '[true,true]' || { _v2_down; return 1; }
  _v2_unhold
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  local before code; before="$(jq -c 'select(.kind == "resolution")' "$T/inbox/alpha.jsonl" | wc -l)"
  code="$(curl -s -m 20 -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d "{\"id\":\"$id\",\"action\":\"answer\",\"value\":\"1\"}" "http://127.0.0.1:$DASH_PORT/api/decide")"
  [ "$code" != 200 ] || { echo "an answer to a card answered while down was accepted"; _v2_down; return 1; }
  assert_eq "$(jq -c 'select(.kind == "resolution")' "$T/inbox/alpha.jsonl" | wc -l)" "$before" || { _v2_down; return 1; }
  _v2_wait_for 30 bash -c "curl -sf -m 20 '$(_v2_url 'decisions?ws=all')' | jq -e '(.loading | length == 0) and (([.items[].id] | index(\"$id\")) == null)' >/dev/null" \
    || { echo "the live list still shows the card"; _v2_down; return 1; }
  _v2_down
}

# A copy of a repo withheld since it was made is filtered out when it is served: its PRs are not on the page.
test_v2_saved_copy_filters_a_repo_withheld_since_it_was_made() {
  _v2_boot
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready home all || { echo "no saved home copy"; _v2_down; return 1; }
  [ "$(jq '[.v.prs[] | select(.repo == "widget")] | length' "$(_v2_saved_file home all)")" -gt 0 ] || { echo "the copy holds no widget PR to withhold"; _v2_down; return 1; }
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n' > "$T/alpha/workspace.yaml"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.prs[] | select(.repo == "widget")] | length)]' "$T/last.json")" '[true,0]' || { _v2_down; return 1; }
  _v2_down
}

# The answer a copy is made of can come from reads older than the change that withheld the repo: each is served while its next
# read runs. So the ask right after the change must not leave a copy that holds the repo and carries the new files' stamp.
# Home's PRs and counts, and a line of Activity that names a PR of it only in its text.
test_v2_saved_copy_made_from_reads_before_a_withholding_never_shows_the_repo() {
  export CEL_DASH_SAVE_EVERY_MS=0
  _v2_boot
  printf '{"id":"1000000000000000009","ts":"%s","to":"root","from":"steward","kind":"blocked","message":"widget#9 has no reviewer"}\n' "$(_v2_ago 60)" >> "$T/inbox/alpha.jsonl"
  _v2_saved_ready home all && _v2_saved_ready news all || { echo "no saved copies"; _v2_down; return 1; }
  _v2_wait_for 20 bash -c "curl -sf -m 20 '$(_v2_url 'news?ws=all')' >/dev/null; jq -e '[.v.items[].text] | any(test(\"widget#9\"))' '$(_v2_saved_file news all)' >/dev/null" || { echo "Activity never listed the line"; _v2_down; return 1; }
  [ "$(jq '[.v.prs[] | select(.repo == "widget")] | length' "$(_v2_saved_file home all)")" -gt 0 ] || { echo "the copy holds no widget PR to withhold"; _v2_down; return 1; }
  sleep 4 # past the time each read is kept, so the next ask is given the old one while a new one runs
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n' > "$T/alpha/workspace.yaml"
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; _v2_get "$(_v2_url 'news?ws=all')" >/dev/null
  sleep 2 # an answer does not wait for its copy
  _v2_restart_held 5 || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.prs[] | select(.repo == "widget")] | length), ([.products[] | select(.name == "widget") | .prs.open] | add // 0)]' "$T/last.json")" '[true,0,0]' || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'news?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.items[] | select((.repo == "widget") or (.text | test("widget#")))] | length), (.items | length > 0)]' "$T/last.json")" '[true,0,true]' || { _v2_down; return 1; }
  _v2_unhold; _v2_down
}

# A copy made before the repo was withheld: with its PRs go their counts, the agent working on one keeps its row without it, and
# a "could not be read" that names the repo; an Activity line naming a PR of it goes too, and the rest of both stays.
test_v2_saved_copy_drops_every_mention_of_a_repo_withheld_since() {
  _v2_boot
  _v2_saved_ready home all && _v2_saved_ready news all || { echo "no saved copies"; _v2_down; return 1; }
  local f; f="$(_v2_saved_file home all)"
  jq '.v.unavailable += ["prs:widget"] | .v.reasons["prs:widget"] = "no access"
    | .v.agents = [{name:"widget-orch",ws:"alpha",product:"widget",role:"product agent",status:"working",repo:"widget",pr:9},
                   {name:"widget-pr-9-review",ws:"alpha",product:"widget",role:"reviewer",status:"working",repo:"widget",pr:9},
                   {name:"root",ws:"box",product:null,role:"core",status:"idle"}]' "$f" > "$T/f" && cat "$T/f" > "$f"
  f="$(_v2_saved_file news all)"
  jq --arg ts "$(_v2_ago 5)" '.v.items = [{ts:$ts,ws:"alpha",kind:"built",text:"widget run finished: opened widget#9"},{ts:$ts,ws:"alpha",kind:"incident",text:"provider down"}]' "$f" > "$T/f" && cat "$T/f" > "$f"
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n' > "$T/alpha/workspace.yaml"
  _v2_restart_held 5 || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, (.prs | length), ([.products[].prs.open] | add // 0), (.unavailable | index("prs:widget")), (.reasons | keys)]' "$T/last.json")" '[true,0,0,null,[]]' || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.agents[] | [.name, .pr, .repo]]' "$T/last.json")" '[["widget-orch",null,null],["root",null,null]]' || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.products[] | select(.name == "widget") | .agents.total]' "$T/last.json")" '[1]' || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'news?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.items[].text]' "$T/last.json")" '["provider down"]' || { _v2_down; return 1; }
  _v2_unhold; _v2_down
}

# A copy is stricter than the live pages: a row that names a PR of a withheld repo only in its words or by a link is left out
# too - an Inbox card, another repo's PR, an agent's error - and so is any row naming a PR when the withheld ones cannot be read.
test_v2_saved_copy_leaves_out_a_row_that_names_a_withheld_repo_in_its_words() {
  _v2_boot
  _v2_saved_ready home all && _v2_saved_ready decisions all || { echo "no saved copies"; _v2_down; return 1; }
  local f; f="$(_v2_saved_file decisions all)"
  jq '.v.items = [{id:"1",workspace:"alpha",title:"in its words",context:"wait for\nwidget#9 first",prs:[]},
      {id:"2",workspace:"alpha",title:"in an option",options:[{label:"a",effect:"closes widget#9"}]},
      {id:"3",workspace:"alpha",title:"by a link",happened:"see https://example.invalid/alpha/widget/pull/9",prs:[]},
      {id:"4",workspace:"alpha",title:"another repo",context:"after gadget#4 and mywidget#9",prs:[]},
      {id:"5",workspace:"alpha",title:"no PR at all",context:"the widget style",prs:[]}] | .v.deferred = .v.items' "$f" > "$T/f" && cat "$T/f" > "$f"
  f="$(_v2_saved_file home all)"
  jq '.v.prs = [{ws:"alpha",repo:"gadget",number:4,title:"after widget#9",review:"APPROVED"},{ws:"alpha",repo:"gadget",number:5,title:"on its own",review:"APPROVED"}]
    | .v.agents = [{name:"widget-orch",ws:"alpha",product:"widget",role:"product agent",status:"blocked",error:{message:"cannot push widget#9",since:null}}]
    | (.v.products[] | select(.name == "widget") | .agent) = {name:"widget-orch",status:"blocked",error:{message:"cannot push widget#9",since:null}}' "$f" > "$T/f" && cat "$T/f" > "$f"
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:alpha/widget.git\n    read_only: true\n' > "$T/alpha/workspace.yaml"
  _v2_restart_held 5 || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'decisions?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, [.items[].id], [.deferred[].id]]' "$T/last.json")" '[true,["4","5"],["4","5"]]' || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, [.prs[].number], [.agents[] | [.name, .status, .error]]]' "$T/last.json")" '[true,[5],[["widget-orch","blocked",null]]]' || { _v2_down; return 1; }
  ! grep -q 'widget#9' "$T/last.json" || { echo "still named: $(grep -o '.\{60\}widget#9' "$T/last.json" | head -2)"; _v2_down; return 1; }
  # the workspace's file cannot be read: which repos are withheld is not known, so a card naming any PR is left out
  printf 'name: [alpha\n' > "$T/alpha/workspace.yaml"
  _v2_restart_held 5 || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'decisions?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, [.items[].id]]' "$T/last.json")" '[true,["5"]]' || { _v2_down; return 1; }
  _v2_unhold; _v2_down
}

# One slow source after a restart holds back only itself: once the first live read is in, everything else is live - a card
# asked after the copy was made is counted - and only the part still being read is the copy's, named and with its time.
test_v2_one_slow_source_after_a_restart_holds_back_only_itself() {
  _v2_boot
  _v2_saved_ready home all && _v2_saved_ready news all || { echo "no saved copies"; _v2_down; return 1; }
  local at asks prs; at="$(jq -r .at "$(_v2_saved_file home all)")"; asks="$(jq '.v.needsYou.total' "$(_v2_saved_file home all)")"
  local shown='[([.prs[] | "\(.ws)/\(.repo)#\(.number)"] | sort), ([.products[] | select(.name == "widget") | .prs.open] | add)]'
  prs="$(jq -c ".v | $shown" "$(_v2_saved_file home all)")"
  mv "$T/bin/gh" "$T/bin/gh.fast"; printf '#!/usr/bin/env bash\nsleep 60\nexec "%s" "$@"\n' "$T/bin/gh.fast" > "$T/bin/gh"; chmod +x "$T/bin/gh"
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --title "pick a colour" --option "red::quick" --option "blue::pretty" --recommend 2 \
    --context "The widget colour is needed before the beta build can ship. Option one, red, ships today with a known gap in the hover state and costs nothing more. Option two, blue, waits a day for the new shading and breaks nothing. I recommend option two because the beta build is public; if nobody answers, the build waits." >/dev/null 2>&1 || { echo "no card made"; _v2_down; return 1; }
  _v2_relaunch || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c .saved "$T/last.json")" true || { _v2_down; return 1; }
  _v2_wait_for 12 bash -c "curl -sf -m 20 '$(_v2_url 'home?ws=all')' > '$T/last.json' && jq -e --argjson n $((asks + 1)) '(.saved != true) and .needsYou.total == \$n' '$T/last.json' >/dev/null" \
    || { echo "Home stayed on its copy: $(jq -c '{saved, loading, needsYou, from_copy}' "$T/last.json")"; _v2_down; return 1; }
  assert_eq "$(jq -c '[(.from_copy | length > 0), (.from_copy | all(startswith("prs"))), .as_of, ([.prs[].number] | index(9) != null), (.loading | index("agents")), (.loading | index("decisions"))]' "$T/last.json")" \
    "[true,true,\"$at\",true,null,null]" || { _v2_down; return 1; }
  # the copy's PRs, each once, and counted so
  assert_eq "$(jq -c "$shown" "$T/last.json")" "$prs" || { _v2_down; return 1; }
  # Activity: what landed is still shown while gh is asked again, with what the other sources say now
  _v2_wait_for 12 bash -c "curl -sf -m 20 '$(_v2_url 'news?ws=all')' > '$T/last.json' && jq -e '(.saved != true) and ([.items[].text] | any(test(\"pick a colour\")))' '$T/last.json' >/dev/null" \
    || { echo "Activity stayed on its copy: $(jq -c '{saved, loading, from_copy}' "$T/last.json")"; _v2_down; return 1; }
  _v2_down
}

# A copy of a workspace the registry no longer names is not served: its filter is a 400, and the copy of another filter
# shows nothing of it.
test_v2_saved_copy_of_an_unregistered_workspace_is_not_served() {
  _v2_boot
  _v2_get "$(_v2_url 'home?ws=bundle')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready home bundle || { echo "no saved bundle copy"; _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready home all || { echo "no saved all copy"; _v2_down; return 1; }
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  _v2_relaunch || { _v2_down; return 1; }
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "$(_v2_url 'home?ws=bundle')")" 400 || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[(.saved // false), ([.products[].ws] | index("bundle") == null), ([.workspaces[]] | index("bundle") == null)]' "$T/last.json")" '[true,true,true]' || { _v2_down; return 1; }
  _v2_down
}

# A copy another build or shape wrote is ignored, and so is one that cannot be read: the page is told it is reading.
test_v2_saved_copy_from_another_build_or_shape_or_unreadable_is_ignored() {
  _v2_boot
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready home all || { echo "no saved home copy"; _v2_down; return 1; }
  local f bad; f="$(_v2_saved_file home all)"
  # stopped before its copy is changed: a read still under way would write a good one over it
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  cp "$f" "$T/good.json"
  # each is the good copy with that one thing wrong, so nothing else can be why it is ignored
  for bad in '.build = "b108.0"' '.shape = "home/0"' unreadable; do
    _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
    if [ "$bad" = unreadable ]; then printf '%s' '{"at": "not a copy' > "$f"; else jq -c "$bad" "$T/good.json" > "$f"; fi
    _v2_relaunch || { _v2_down; return 1; }
    assert_eq "$(curl -s -m 20 -o "$T/last.json" -w '%{http_code}' "$(_v2_url 'home?ws=all')")" 200 || { echo "copy: $bad"; _v2_down; return 1; }
    assert_eq "$(jq -c '(.saved // false)' "$T/last.json")" 'false' || { echo "copy: $bad"; _v2_down; return 1; }
  done
  # and the good copy itself is served
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  cp "$T/good.json" "$f"
  _v2_restart_held 5 || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'home?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '(.saved // false)' "$T/last.json")" 'true' || { echo "the good copy was not served"; _v2_down; return 1; }
  _v2_unhold; _v2_down
}

# A copy is private (0600 in a 0700 folder), written whole and renamed, and at most once a minute: asks within it write nothing.
test_v2_saved_copies_are_private_atomic_and_written_at_most_once_a_minute() {
  _v2_boot
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready home all || { echo "no saved home copy"; _v2_down; return 1; }
  local d="$T/state/dash-saved" f; f="$(_v2_saved_file home all)"
  assert_eq "$(stat -c %a "$d")" 700 || { _v2_down; return 1; }
  assert_eq "$(stat -c %a "$f")" 600 || { _v2_down; return 1; }
  assert_eq "$(find "$d" -name '*.tmp' | wc -l)" 0 || { _v2_down; return 1; }
  local before; before="$(sha256sum "$f")"
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; _v2_get "$(_v2_url 'home?ws=all')" >/dev/null
  assert_eq "$(sha256sum "$f")" "$before" || { _v2_down; return 1; }
  _v2_down
}

# A live read that fails after a restart says so with the copy's age: the answer names the failed read, and carries when the
# last good one was made. The page is not left showing a restart's copy as current once the live read has landed.
test_v2_saved_copy_says_a_failed_live_read_with_its_age() {
  _v2_boot
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready home all || { echo "no saved home copy"; _v2_down; return 1; }
  local at; at="$(jq -r .at "$(_v2_saved_file home all)")"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
  _v2_relaunch || { _v2_down; return 1; }
  _v2_wait_for 40 bash -c "curl -sf -m 20 '$(_v2_url 'home?ws=all')' | jq -e '(.saved != true) and (.unavailable | length > 0)' >/dev/null" \
    || { echo "the failed live read was not named"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'home?ws=all')" | jq -r '.last_good_as_of')" "$at" || { _v2_down; return 1; }
  _v2_down
}

# Activity says what is new since THIS browser last looked: browsers that ask at the same moment never get each other's answer.
test_v2_activity_asked_by_several_browsers_at_once_counts_for_each() {
  _v2_boot
  local round s pids
  for round in 1 2 3 4; do
    pids=()
    for s in 60 3600 86400; do
      printf '%s' "$(_v2_ago "$s")" > "$T/at.$s"
      curl -sf -m 20 "$(_v2_url "news?ws=alpha&at=$(cat "$T/at.$s")")" > "$T/news.$s" & pids+=("$!")
    done
    wait "${pids[@]}" || { echo "round $round: no answer"; _v2_down; return 1; }
    for s in 60 3600 86400; do
      assert_eq "$(jq -r '.seen | sub("\\.\\d+Z$"; "Z")' "$T/news.$s")" "$(sed 's/\.[0-9]*Z$/Z/' "$T/at.$s")" || { echo "round $round"; _v2_down; return 1; }
    done
  done
  _v2_down
}

# With gh failing and no copy, home answers 200 at once: its failed reads named as unavailable, nothing left in `loading` once
# they have failed. A 502 here would keep a copy up for ever (the page never settles).
test_v2_home_answers_when_gh_fails_and_there_is_no_copy() {
  _v2_boot_failing_gh
  local code; code="$(curl -s -m 30 -o "$T/last.json" -w '%{http_code}' "$(_v2_url 'home?ws=all')")"
  assert_eq "$code" 200 || { echo "home answered $code: $(head -c 300 "$T/last.json")"; _v2_down; return 1; }
  _v2_wait_for 30 bash -c "curl -sf -m 20 '$(_v2_url 'home?ws=all')' | jq -e '.loading == [] and (.unavailable | length > 0)' >/dev/null" \
    || { echo "home never settled: $(curl -s -m 20 "$(_v2_url 'home?ws=all')" | jq -c '{loading, unavailable}')"; _v2_down; return 1; }
  _v2_down
}

# A PR that landed while the dashboard was down shows from the copy, marked as a copy; a land of it is refused by the server
# (cel says it is not open), and the copy neither holds the land back nor lands it.
test_v2_a_pr_landed_while_down_shows_from_the_copy_and_a_land_is_refused_by_the_server() {
  _v2_boot
  _v2_get "$(_v2_url 'home?ws=all')" >/dev/null || { _v2_down; return 1; }
  _v2_saved_ready home all || { echo "no saved home copy"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.v.prs[]? | .number] | index(9) != null' "$(_v2_saved_file home all)")" true || { _v2_down; return 1; }
  # while it was down the PR landed: gh no longer lists it open, and cel refuses a land of a PR that is not open
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
  mv "$T/bin/cel" "$T/bin/cel.real"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "pr land" ]; then echo "PR widget#9 is not open" >&2; exit 1; fi\nexec "%s" "$@"\n' "$T/bin/cel.real" > "$T/bin/cel"; chmod +x "$T/bin/cel"
  _v2_restart_held 3 || { _v2_down; return 1; }
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  # the copy answers first, and it still holds the PR, marked as a copy
  _v2_get "$(_v2_url 'home?ws=all')" > "$T/last.json" || { _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, ([.prs[]? | .number] | index(9) != null)]' "$T/last.json")" '[true,true]' || { _v2_down; return 1; }
  # the server refuses the land: the copy does not
  local code; code="$(curl -s -m 20 -o "$T/land.json" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" \
    -d '{"prs":[{"ws":"alpha","repo":"widget","number":9}]}' "http://127.0.0.1:$DASH_PORT/api/actions/land-all")"
  assert_eq "$code" 202 || { _v2_down; return 1; }
  _v2_wait_for 20 bash -c "curl -sf -m 20 'http://127.0.0.1:$DASH_PORT/api/actions/land-all' | jq -e '.run.done == true' >/dev/null" \
    || { echo "the land did not end"; _v2_down; return 1; }
  assert_eq "$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/actions/land-all" | jq -r '[.run.prs[0].state, .run.prs[0].said] | join(" | ")')" \
    "refused | PR widget#9 is not open" || { _v2_down; return 1; }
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

test_v2_accounts_pools_survive_a_restart_while_the_gateway_is_down() {
  _v2_boot; _v2_pools_fixture
  _v2_wait_for 40 _v2_pools_answer || { echo "no pools answer before the restart"; _v2_down; return 1; }
  touch "$T/pools-down"
  _v2_relaunch || { echo "relaunch failed"; return 1; }
  _v2_wait_for 40 _v2_pools_served || { echo "no saved pools with their time after the restart"; _v2_down; return 1; }
  _v2_down
}

# The Backlog search matches the backlog the page holds (the same read, archive included) and runs no cel process: the
# same answer as the client's rule (tools/dash/app/src/backlog.ts), and it survives a restart on the saved list.
test_v2_backlog_saved_list_survives_a_restart_and_a_search_runs_no_cel() {
  export CEL_DASH_BACKLOG_TTL_MS=2000  # these watch a refresh after a failure with no file moved: the net TTL, short
  _v2_boot; _v2_backlog_fixture
  _v2_wait_for 40 _v2_backlog_has_b1 || { echo "no backlog list"; _v2_down; return 1; }
  local s; s="$(_v2_get "$(_v2_url 'backlog/search?ws=alpha&q=first')")"
  assert_eq "$(printf '%s' "$s" | jq -c '[.items[].id]')" '["b1"]' || { _v2_down; return 1; }
  assert_eq "$(_v2_backlog_searches)" "0" || { echo "a search ran cel"; _v2_down; return 1; }
  touch "$T/backlog-down"
  _v2_relaunch || { echo "relaunch failed"; return 1; }
  _v2_wait_for 40 _v2_backlog_saved || { echo "no saved backlog after the restart"; _v2_down; return 1; }
  s="$(_v2_get "$(_v2_url 'backlog/search?ws=alpha&q=first')")"
  assert_eq "$(printf '%s' "$s" | jq -c '[.items[].id]')" '["b1"]' || { _v2_down; return 1; }
  _v2_down
}

# THE SHARED FIXTURE (tools/dash/app/src/test/fixtures/backlog-search.json) as cel's own files: each product's working file and
# its archive, in each workspace's declared product order. `$T/backlog` runs the real cel, so the dashboard's reads and cel's
# `backlog search` read the same files.
_v2_backlog_parity_fixture() {
  local G="$CEL_ROOT/tools/dash/app/src/test/fixtures/backlog-search.json" ws p arch f
  printf '#!/usr/bin/env bash\nexec "%s/bin/cel" "$@"\n' "$CEL_ROOT" > "$T/backlog"
  chmod +x "$T/backlog"
  for ws in alpha bundle; do
    mkdir -p "$T/$ws/.cel"
    {
      printf 'name: %s\nproducts:\n' "$ws"
      jq -r --arg ws "$ws" '[.items[] | select(.ws == $ws) | .product] | unique[] | "  - name: \(.)\n    repos: [r-\(.)]"' "$G"
      printf 'repos:\n'
      jq -r --arg ws "$ws" '[.items[] | select(.ws == $ws) | .product] | unique[] | "  - name: r-\(.)\n    url: git@github.com:someone/r-\(.).git"' "$G"
    } > "$T/$ws/workspace.yaml"
    for p in $(jq -r --arg ws "$ws" '[.items[] | select(.ws == $ws) | .product] | unique[]' "$G"); do
      mkdir -p "$T/$ws/.cel/products/$p"
      for arch in false true; do
        f=backlog.yaml; [ "$arch" = true ] && f=backlog.archive.yaml
        jq -c --arg ws "$ws" --arg p "$p" --argjson a "$arch" '[.items[] | select(.ws == $ws and .product == $p and (.archived == $a))] as $its
          | {product: $p, next: (([$its[].id[1:] | tonumber] | max // 0) + 1), items: [$its[] | del(.ws, .product, .archived)]}' "$G" > "$T/$ws/.cel/products/$p/$f"
      done
    done
  done
}
_v2_parity_ready() { _v2_get "$(_v2_url 'backlog/search?ws=all&q=SPRING')" | jq -e '(.items | length) == 4 and (.loading | length) == 0' >/dev/null; }

# THE PARITY, one fixture, three answers: for every case, cel's own `backlog search --all --json` in each workspace (a real run),
# and the route's answer must hold the same ids as sets, and the route's order must be the fixture's. The page's rule answers the
# same cases in tools/dash/app/src/test/backlog-search.test.ts against the same file.
test_v2_backlog_search_agrees_with_cel_on_the_shared_fixture() {
  export CEL_DASH_BACKLOG_TTL_MS=2000
  _v2_boot; _v2_backlog_parity_fixture
  _v2_wait_for 40 _v2_parity_ready || { echo "the fixture backlog did not load"; _v2_down; return 1; }
  local G="$CEL_ROOT/tools/dash/app/src/test/fixtures/backlog-search.json" n i q words cel_ids route_json route_ids route_order expect expect_order
  n="$(jq '.cases | length' "$G")"
  for i in $(seq 0 $((n - 1))); do
    q="$(jq -r ".cases[$i].query" "$G")"
    read -ra words <<< "$q"
    expect="$(jq -r ".cases[$i].expect[]" "$G" | sort)"
    expect_order="$(jq -r ".cases[$i].expect[]" "$G")"
    cel_ids="$(for ws in alpha bundle; do "$T/bin/cel" backlog search "${words[@]}" --all --json --workspace "$ws" | jq -r --arg ws "$ws" '.[] | "\($ws)/\(.product)/\(.id)"'; done | sort)"
    route_json="$(_v2_get "$(_v2_url "backlog/search?ws=all&q=$(jq -rn --arg q "$q" '$q | @uri')")")"
    route_ids="$(printf '%s' "$route_json" | jq -r '.items[] | "\(.ws)/\(.product)/\(.id)"' | sort)"
    route_order="$(printf '%s' "$route_json" | jq -r '.items[] | "\(.ws)/\(.product)/\(.id)"')"
    assert_eq "$cel_ids" "$expect" || { echo "cel disagrees on: $q"; _v2_down; return 1; }
    assert_eq "$route_ids" "$expect" || { echo "the route disagrees on: $q"; _v2_down; return 1; }
    assert_eq "$route_order" "$expect_order" || { echo "the route's order differs on: $q"; _v2_down; return 1; }
  done
  _v2_down
}

# THE HOSTS FEED AFTER A RESTART. The sandbox list and the pipeline runs are answered from fixtures, and held while $T/hosts-held
# exists, so a restarted dashboard can only answer from its saved copies.
_v2_hosts_stub() {
  cat >"$T/bin/cel" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/cel.log"
while [ -f "$T/hosts-held" ] && { [ "\$1 \$2" = "sandbox list" ] || [ "\$1 \$2" = "pipeline run" ]; }; do sleep 0.2; done
case "\$1 \$2" in
  "sandbox list") printf '[{"id":"sbx-1","provider":"daytona","state":"running","owner":"alpha-orch","workspace":"alpha","life":{"history":[{"state":"running","at":1700000000}]}}]'; exit 0 ;;
  "pipeline run") printf '[]'; exit 0 ;;
esac
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$T/bin/cel"
}
_v2_hosts_whole() { _v2_get "$(_v2_url hosts)" | jq -e '.sandboxes != null and .week != null and (.loading | length) == 0' >/dev/null; }

# both parts were read before the restart: after it, with every read held, both come from their saved copies at once, each with
# the time it was read, and nothing in the answer calls a part current or fresh (the age is the only word for it)
test_v2_hosts_after_a_restart_serves_both_saved_parts_with_their_own_times() {
  _v2_boot; _v2_hosts_stub
  _v2_wait_for 60 _v2_hosts_whole || { echo "no hosts read before the restart"; _v2_down; return 1; }
  local before at_sb at_wk after
  before="$(_v2_get "$(_v2_url hosts)")"
  at_sb="$(printf '%s' "$before" | jq -r .sandboxes_at)"; at_wk="$(printf '%s' "$before" | jq -r .week_at)"
  assert_eq "$(jq -r .at "$T/state/dash-saved/hosts.sandboxes.json")" "$at_sb" || { _v2_down; return 1; }
  assert_eq "$(jq -r .at "$T/state/dash-saved/hosts.week.json")" "$at_wk" || { _v2_down; return 1; }
  touch "$T/hosts-held"
  _v2_relaunch || { echo "relaunch failed"; _v2_down; return 1; }
  after="$(_v2_get "$(_v2_url hosts)")"
  assert_eq "$(printf '%s' "$after" | jq -c '[.sandboxes != null, .week != null, .loading]')" '[true,true,[]]' || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$after" | jq -r .sandboxes_at)" "$at_sb" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$after" | jq -r .week_at)" "$at_wk" || { _v2_down; return 1; }
  assert_eq "$(printf '%s' "$after" | jq -r 'keys | map(select(test("current|fresh|stale"; "i"))) | join(",")')" "" || { _v2_down; return 1; }
  rm -f "$T/hosts-held"; _v2_down
}

# with no saved copy, both parts are named as still being read after a restart: not empty, not zero, not failed
test_v2_hosts_after_a_restart_with_no_saved_copy_names_both_parts_loading() {
  _v2_boot; _v2_hosts_stub; touch "$T/hosts-held"
  local h
  h="$(_v2_get "$(_v2_url hosts)")"
  assert_eq "$(printf '%s' "$h" | jq -c '[.sandboxes, .week, .loading]')" '[null,null,["sandboxes","week"]]' || { _v2_down; return 1; }
  rm -f "$T/hosts-held"; _v2_down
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
