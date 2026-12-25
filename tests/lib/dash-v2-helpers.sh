# shellcheck shell=bash
# The dashboard v2 data feeds (/api/v2/*) and its one control door
# (/api/v2/act). Every feed is read against a fixture inbox, sample
# ring and a stub gh that logs its argv - so "one gh pass serves three cards"
# is a line count, not a hope.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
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
[ -f "$T/hold" ] && sleep "\$(cat "$T/hold")"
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
[ -f "$T/hold" ] && sleep "\$(cat "$T/hold")"
# a launch, a restart or a stop is only recorded, argument by argument: a test never starts or stops a pane
case "\$1 \$2" in "agent start"|"agent restart"|"agent stop") printf '%q ' "\$@" >> "$T/run.log"; printf '\n' >> "$T/run.log"; [ -x "$T/on-run" ] && "$T/on-run"; exit 0;; esac
if [ "\$1 \$2" = "inbox export" ] && [ -x "$T/export" ]; then "$T/export" "\$@"; exit \$?; fi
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







# AN UNREAD ONE IS NOT A PACE (AH-261118). Hours without a read, `cel quota`
# marks the window `unread`: still drawn with its last number, never
# projected, and at risk only when spent - the same rule as the steward's
# quota_at_risk.
_v2_unread_fixture() { # <used-pct>
  local read; read="$(date -u -d "@$(( $(date +%s) - 3 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  jq --arg r "$read" --argjson u "$1" '.subscriptions[1].windows[0] |= (.used_pct = $u | .stale = true | .read_at = $r | .unread = true)' \
    "$T/quota.json" > "$T/q.json" && mv "$T/q.json" "$T/quota.json"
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




# Bounded waits: a check is polled until it passes, for at most the given seconds
# (the waits in test_dash_app_shell_feed_* are the same shape).
_v2_wait_for() { local n=$(( $1 * 2 )) i; shift; for i in $(seq 1 "$n"); do "$@" && return 0; sleep 0.5; done; return 1; }
# the server restarts on the same state folder: what it saved stays
_v2_relaunch() {
  _dash_stop_group "${DASH_PID:-}"; DASH_PID=""
  _dash_launch "$T/dash2.log" "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\",\"slug\":\"alpha/widget\"}],\"services\":[]}" "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
}
# b108: while $T/hold exists, the stubs' cel and gh reads wait the seconds it names first. A restart with the reads held
# shows what a saved copy answers before any live read can.
_v2_hold() { printf '%s' "$1" > "$T/hold"; }
_v2_unhold() { rm -f "$T/hold"; }
_v2_saved_file() { printf '%s/state/dash-saved/%s.%s.json' "$T" "$1" "$2"; }
# the page's own ask for a screen's copy: a copy is written by a whole read, so the wait asks until one lands
_v2_ask_of() { if [ "$1" = pipeline ]; then printf 'pipeline?ws=%s&product=%s' "${2%%.*}" "${2#*.}"; else printf '%s?ws=%s' "$1" "$2"; fi; }
_v2_saved_ready() { _v2_wait_for 60 bash -c "curl -sf -m 20 '$(_v2_url "$(_v2_ask_of "$1" "$2")")' >/dev/null; test -s '$(_v2_saved_file "$1" "$2")'"; }
# one GET: its time in ms, its body left in $T/last.json
_v2_timed() { local t0 t1; t0="$(date +%s%N)"; curl -sf -m 20 -o "$T/last.json" "$1" || return 1; t1="$(date +%s%N)"; echo $(( (t1 - t0) / 1000000 )); }
# the server stops and starts again on the same state folder, with every read held for $1 seconds
_v2_restart_held() { _v2_hold "$1"; _v2_relaunch; }
# one screen's first content after a restart: its saved copy at once (under 500 ms), marked (saved, as_of) and read live
# behind it. $1 saved kind, $2 saved key, $3 the feed's url, $4 a jq condition the answer must meet
_v2_saved_screen() {
  _v2_boot
  _v2_get "$(_v2_url "$3")" >/dev/null || { echo "no live $1 answer"; _v2_down; return 1; }
  _v2_saved_ready "$1" "$2" || { echo "no saved $1 copy"; _v2_down; return 1; }
  _v2_restart_held 5 || { _v2_down; return 1; }
  local ms; ms="$(_v2_timed "$(_v2_url "$3")")" || { echo "no answer after the restart"; _v2_down; return 1; }
  [ "$ms" -lt 500 ] || { echo "$1 answered in $ms ms after a restart"; _v2_down; return 1; }
  assert_eq "$(jq -c '[.saved, (.as_of | type)]' "$T/last.json")" '[true,"string"]' || { _v2_down; return 1; }
  assert_eq "$(jq -c "$4" "$T/last.json")" 'true' || { echo "answer: $(jq -c '{saved, loading, agents: (.agents | length), products: (.products | length), workspaces}' "$T/last.json")"; _v2_down; return 1; }
  _v2_unhold; _v2_down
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

# Past their age limit the rows are no answer: none is used, and the home still names approvals unavailable.
_v2_approvals_aged() {
  _v2_get "$(_v2_url 'home?ws=all')" | jq -e \
    '(.unavailable | index("approvals") != null) and .approvals_as_of == null and ([.prs[] | select(.number == 9) | .review] != ["APPROVED"])' >/dev/null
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

# An approval is for one head: the PR's head comes from the forge list, the approval
# from cel pr approvals, and a row for another head approves nothing.
_v2_head_fixture() { # <head the approval is for>: the PR's head is sha-pushed
  sed -i 's|"headRefName":"ABC-3-clash"|"headRefName":"ABC-3-clash","headRefOid":"sha-pushed"|' "$T/bin/gh"
  printf '%s' "$1" > "$T/approvals-head"
}
_v2_review_of_9() { _v2_get "$(_v2_url 'home?ws=all')" | jq -r '.prs[] | select(.number == 9) | .review'; }
_v2_review_is() { [ "$(_v2_review_of_9)" = "$1" ]; }
_v2_review_of_n() { _v2_get "$(_v2_url 'home?ws=all')" | jq -r --argjson n "$1" '.prs[] | select(.number == $n) | .review'; }
_v2_review_of_n_is() { [ "$(_v2_review_of_n "$1")" = "$2" ]; }
_v2_listed_and_still_reading() { _v2_get "$(_v2_url 'home?ws=all')" | jq -e '(.loading | index("approvals") != null) and ([.prs[] | select(.number == 9)] | length == 1)' >/dev/null; }
_v2_ran() { _v2_get "$(_v2_url 'home?ws=all')" >/dev/null; grep -q '^ok$' "$T/approvals.outcome" 2>/dev/null; }

# The gateway goes down while the server runs: the last good pools stay, with their
# time and cel's words, and a restart serves the same time - never the failure as fresh.
_v2_gateway_failed() { _v2_get "$(_v2_url 'accounts')" | jq -e '.error != null' >/dev/null; }
_v2_pools_as() { _v2_get "$(_v2_url 'accounts')" | jq -e --arg g "$1" '[(.pools // [])[].name] == ["work"] and .as_of == $g' >/dev/null; }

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
# each open item's first linked PR's address, read from the item's own part (b275: the first answer holds no PRs), as [ws, url]
_v2_item_urls() {
  local ws p id
  _v2_get "$(_v2_url 'backlog?ws=all')" | jq -r '.items[] | [.ws, .product, .id] | @tsv' | while IFS=$'\t' read -r ws p id; do
    _v2_get "$(_v2_url "backlog/item?ws=$ws&product=$p&id=$id")" | jq -c --arg ws "$ws" '[$ws, .item.prs[0].url]'
  done | jq -cs 'sort'
}
_v2_links_ready() { _v2_item_urls | jq -e 'length == 2 and all(.[1] != null)' >/dev/null; }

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
# the open items are the first answer's; the archive is its own part (b275), and the two together are the whole backlog
_v2_archive_kept() {
  { _v2_get "$(_v2_url 'backlog?ws=alpha')"; _v2_get "$(_v2_url 'backlog/list?ws=alpha&part=archived')"; } | jq -s -e '([.[1].items[] | select(.archived == true) | .id] == ["a9"]) and ([.[0].items[].id, .[1].items[].id] | sort == ["a9", "b1"])' >/dev/null
}
_v2_archive_named() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -e '.unavailable | index("archive:alpha") != null' >/dev/null; }
_v2_archive_unnamed() { ! _v2_archive_named; }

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
    node "$CEL_ROOT/tests/lib/dash-page.mjs" "$DASH_PORT" 20 --finished >/dev/null
    # A fast empty or failed feed must not pass this gate. News has already
    # populated the backlog cache; inspect it once outside the timed window.
    { _v2_get "$(_v2_url 'backlog?ws=all')"; _v2_get "$(_v2_url 'backlog/list?ws=all&part=done')"; _v2_get "$(_v2_url 'backlog/list?ws=all&part=archived')"; } | jq -s -e '(.[0].items | length) + (.[1].items | length) + (.[2].items | length) == 12 and ([.[0].products[] | select(.done == 1 and .archived == 1)] | length) == 4 and (.[1].items | length) == 4 and (.[2].items | length) == 4' >/dev/null || _v2_fail 'expected open, done and archived items in four products'
    _v2_get "$(_v2_url 'runs?ws=all')" | jq -e '(.runs | length) == 4 and all(.runs[]; .steps | index("running") == null) and ([.products[] | select(.pipeline == "valid")] | length) == 4' >/dev/null || _v2_fail 'expected four pipelines with runs'
  fi
  sleep "$([ "$1" = 1 ] && echo 0 || echo 20)"
  local before cpu ticks; before="$(wc -l < "$CEL_SPAWN_LOG")"
  ticks=$(getconf CLK_TCK)
  cpu=$(awk '{print $14+$15+$16+$17}' "/proc/$DASH_PID/stat")
  _v2_bookkeeping &
  local bookkeeping=$!
  if [ "$1" = 1 ]; then node "$CEL_ROOT/tests/lib/dash-page.mjs" "$DASH_PORT" 60 --finished >"$T/page.out"; else sleep 60; fi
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

# EACH FEED READS ITS SOURCE ONCE PER CHANGE (b167). A feed asked again with nothing changed starts no
# child; the change of a file it reads is picked up by the next ask. The children are counted from the
# server's own spawn log (tests/lib/spawn-count.mjs).
_v2_spawned() { local n; n="$(grep -c -- "$1" "$CEL_SPAWN_LOG" 2>/dev/null)"; echo "${n:-0}"; }
_v2_total_spawned() { wc -l < "$CEL_SPAWN_LOG"; }

# asks each feed until <seconds> have passed
_v2_ask_for() { # <seconds> <feed>...
  local end=$(( $(date +%s) + $1 )) f; shift
  while [ "$(date +%s)" -lt "$end" ]; do for f in "$@"; do _v2_get "$(_v2_url "$f")" >/dev/null || true; done; sleep 0.3; done
}
# asks <feed> until <jq filter> is true, for up to 10 s
_v2_until() { # <feed> <jq filter>
  local i; for i in $(seq 1 30); do _v2_get "$(_v2_url "$1")" 2>/dev/null | jq -e "$2" >/dev/null 2>&1 && return 0; sleep 0.3; done; return 1
}











# A CHANGE MADE INSIDE AN INNER READ'S FLOOR SHOWS ONCE THAT FLOOR HAS PASSED. The backlog feed is composed from
# backlogRead, a read with its own floor. The Activity feed (news) reads the same backlog again after a change, and that
# read's floor starts then; a second change, asked while that floor has not passed, must not be kept under the files' new
# stamp for the feed's five minutes: the ask once the floor has passed shows it.
_v2_titles() { _v2_get "$(_v2_url 'backlog?ws=alpha')" | jq -r '[.items[].title] | join(",")'; }

# THE SAME FOR THE PIPELINE FILES: the pipelines feed and the runs feed compose from the one pipeline read of each workspace
# (pfiles), which has its own floor. A file added after another path (runs) read it is shown by the next pipelines ask once
# that floor has passed, not kept for five minutes under the new stamp.
# The feed's first answer that names nothing still being read. An ask just after a change may answer with the list from before,
# marked `loading` (b108); one that gives that list as final is what the caller's check then catches.
_v2_final() { local i b; for i in $(seq 1 60); do b="$(_v2_get "$(_v2_url "$1")")"; jq -e '.loading == []' <<<"$b" >/dev/null && break; sleep 0.1; done; printf '%s\n' "$b"; }
_v2_pipelines_has() { _v2_final 'pipelines?ws=alpha' | jq -e --arg n "$1" '[.products[] | select(.ws == "alpha" and .name == $n and (.pipeline == "valid" or .pipeline == "invalid"))] | length == 1' >/dev/null; }
_v2_runs_settled() { local i; for i in $(seq 1 40); do _v2_get "$(_v2_url 'runs?ws=alpha')" | jq -e '.loading == []' >/dev/null && return 0; sleep 0.25; done; return 1; }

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
# once nothing is still being read: an ask just after a change may answer with the list from before, and says so (b108)
_v2_run_status() { _v2_runs_settled; _v2_get "$(_v2_url 'runs?ws=alpha')" | jq -r '.runs[] | select(.id == "261208-090000-a1b2") | .status'; }





# A RISK CARD'S UI LINE IS READ FROM THE CHECKPOINT RECORDS: the decisions feed composes each risk card's PR from
# the workspace's checkpoint records, so a record that adds the call's UI evidence shows on the next ask past the floor, with no
# inbox change.
_v2_call_ui() { # <pr> <ui files>: a checkpoint call on widget's PR, with that many UI files in it
  printf '{"kind":"call","id":"widget#%s@%s","at":"2026-12-08T09:00:00Z","repo":"widget","pr":%s,"head":"%s","base":"main","call":"block","title":"Settings page","summary":"","score":65,"floors":[],"points":[],"process":[],"signals":{"files":2,"changed_lines":40,"code_files":1,"ui_files":%s,"t2_cases":[],"case_evidence":{}},"mode":"record","rules":"r5","overlay":true}\n' \
    "$1" "$(printf '%040x' "$1")" "$1" "$(printf '%040x' "$1")" "$2"
}
_v2_risk_ui() { _v2_get "$(_v2_url 'decisions?ws=alpha')" | jq -c '[.items[] | select(.group_key == "checkpoint-labels:widget") | .prs[] | .ui]'; }
_v2_risk_ready() { _v2_get "$(_v2_url 'decisions?ws=alpha')" | jq -e '.loading == [] and ([.items[] | select(.group_key == "checkpoint-labels:widget")] | length) == 1' >/dev/null; }

# THE BACKLOG'S TITLES, WITHIN <asks> HALF-SECOND ASKS
_v2_titles_become() {
  local i; for i in $(seq 1 $(( $2 * 2 ))); do [ "$(_v2_titles)" = "$1" ] && return 0; sleep 0.5; done; return 1
}
