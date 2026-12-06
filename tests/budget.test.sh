# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/budget.sh"

# ONE BOX-WIDE AGENT BUDGET (lib/budget.sh): team members and reviewers start
# only while the live HELPERS (reviewers, team members, other) are under the
# limits and the memory floor admits; unknown inventory refuses; product
# agents and core are shown but never counted, and never blocked.

_bud() { # a private herdr roster ($T/roster.json) and no Rex receipts
  T="$(mktemp -d)"; mkdir -p "$T/bin" "$T/rex"
  export CEL_REX_STATE="$T/rex" CEL_CONFIG_FILE="$T/config.yaml"
  printf '{"result":{"agents":[]}}\n' > "$T/roster.json"
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
[ "\$*" = 'agent list' ] || exit 1
[ -f "$T/herdr-down" ] && exit 1
cat "$T/roster.json"
SH
  chmod +x "$T/bin/herdr"
  export PATH="$T/bin:$PATH"
}
_roster() { # <name|cwd>... : one agent per word; a word with a / is a member's cwd
  local w rows='[]' i=0
  for w in "$@"; do
    i=$((i + 1))
    case "$w" in
      */*) rows="$(jq -c --arg c "$w" --arg p "w1:p$i" '. + [{name:("m" + $p), pane_id:$p, cwd:$c, agent_status:"idle"}]' <<< "$rows")" ;;
      *)   rows="$(jq -c --arg n "$w" --arg p "w1:p$i" '. + [{name:$n, pane_id:$p, cwd:"/x", agent_status:"idle"}]' <<< "$rows")" ;;
    esac
  done
  jq -cn --argjson a "$rows" '{result:{agents:$a}}' > "$T/roster.json"
}

test_budget_admits_under_the_limit() {
  _bud; _roster core widget-orch
  local out rc=0
  out="$(budget_admit team-member)" || rc=$?
  assert_eq "$rc:$out" "0:"
  assert_eq "$(budget_admit reviewer >/dev/null; echo $?)" 0
  rm -rf "$T"
}

test_budget_refuses_at_the_limit_for_members_and_reviewers() {
  _bud; _roster core a-orch b-orch c-orch widget-pr-1-review widget-pr-2-review stray \
    w-pr-3-review w-pr-4-review w-pr-5-review w-pr-6-review w-pr-7-review
  local out rc=0
  out="$(budget_admit team-member)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "8 helper agents live, the limit is 8"
  assert_contains "$out" "reviewers 7, team members 0, other 1; not counted: product 3, core 1"
  assert_contains "$out" "not starting a team member"
  rc=0; out="$(budget_admit reviewer)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "not starting a reviewer"
  # one fewer is admitted: the limit is "fewer than", counted exactly
  _roster core a-orch b-orch c-orch widget-pr-1-review widget-pr-2-review stray \
    w-pr-3-review w-pr-4-review w-pr-5-review w-pr-6-review
  assert_eq "$(budget_admit reviewer >/dev/null; echo $?)" 0
  rm -rf "$T"
}

# The owner's box runs 10 product agents and core: none of them is a helper,
# so a reviewer is admitted with no helper live, and the helper limit alone
# refuses - however many product agents run beside it.
test_budget_product_agents_and_core_are_not_counted() {
  _bud; _roster core p1-orch p2-orch p3-orch p4-orch p5-orch p6-orch p7-orch p8-orch \
    /w/.cel/solo/p9/lane-ui /w/.cel/solo/p10/lane-api
  local out rc=0
  out="$(budget_admit reviewer)" || rc=$?
  assert_eq "$rc:$out" "0:"
  assert_eq "$(budget_admit team-member >/dev/null; echo $?)" 0
  assert_eq "$(budget_counts | jq -c '[.total, .products, .core, .helpers]')" '[11,10,1,0]'
  # at the helper limit: 8 helpers beside the same 10 products refuse
  _roster core p1-orch p2-orch p3-orch p4-orch p5-orch p6-orch p7-orch p8-orch \
    /w/.cel/solo/p9/lane-ui /w/.cel/solo/p10/lane-api \
    a-pr-1-review a-pr-2-review /w/.cel/teams/login /w/.cel/teams/login /w/.cel/teams/pay /w/.cel/teams/pay stray1 stray2
  rc=0; out="$(budget_admit reviewer)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "8 helper agents live, the limit is 8"
  assert_contains "$out" "not counted: product 10, core 1"
  rm -rf "$T"
}

test_budget_team_member_limit_is_separate() {
  _bud
  _roster widget-orch /w/.cel/teams/login/wt/a /w/.cel/teams/login /w/.cel/teams/login /w/.cel/teams/pay
  local out rc=0
  out="$(budget_admit team-member)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "4 team members live, the limit is 4"
  # a reviewer is not a team member: 4 helpers of 8 admits it
  assert_eq "$(budget_admit reviewer >/dev/null; echo $?)" 0
  rm -rf "$T"
}

test_budget_reads_limits_from_box_config() {
  _bud; _roster core widget-orch widget-pr-1-review stray
  printf 'budget:\n  max_live_agents: 2\n  max_team_members: 1\n' > "$CEL_CONFIG_FILE"
  local out rc=0
  out="$(budget_admit reviewer)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "2 helper agents live, the limit is 2"
  assert_eq "$(budget_max_team_members)" 1
  rm -rf "$T"
}

# Unknown is not empty: an unreadable or malformed inventory refuses.
test_budget_refuses_when_the_inventory_is_unreadable() {
  _bud; touch "$T/herdr-down"
  local out rc=0
  out="$(budget_admit team-member)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "inventory"
  assert_contains "$out" "unreadable"
  rm -f "$T/herdr-down"; printf '{"result":{"agents":{}}}\n' > "$T/roster.json"
  rc=0; out="$(budget_admit reviewer)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "unreadable"
  rm -rf "$T"
}

test_budget_refuses_under_the_memory_floor() {
  _bud; _roster core
  printf 'MemTotal: 16000000 kB\nMemAvailable: 1024000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' > "$T/meminfo"
  local out rc=0
  out="$(CEL_MEMINFO="$T/meminfo" budget_admit team-member)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "box memory low"
  rm -rf "$T"
}

test_budget_unknown_kind_is_refused() {
  _bud
  assert_eq "$(budget_admit worker >/dev/null; echo $?)" 1
  rm -rf "$T"
}

# Product agents are never counted and never blocked: a full helper budget
# says nothing to them; only the memory floor warns, and they start anyway.
test_budget_product_kind_says_it_starts_anyway() {
  _bud; _roster a b c d e f g h
  local out rc=0
  out="$(budget_admit product)" || rc=$?
  assert_eq "$rc:$out" "0:"
  printf 'MemTotal: 16000000 kB\nMemAvailable: 1024000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' > "$T/meminfo"
  rc=0; out="$(CEL_MEMINFO="$T/meminfo" budget_admit product)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "starts anyway"
  rm -rf "$T"
}

test_budget_classifies_by_role() {
  _bud
  local rows
  rows='{"result":{"agents":[
    {"name":"core","pane_id":"a","cwd":"/c"},
    {"name":"widget-orch","pane_id":"c","cwd":"/w/repos/widget"},
    {"name":"widget-ui","pane_id":"d","cwd":"/w/.cel/solo/widget/lane-ui"},
    {"name":"widget-pr-12-review","pane_id":"e","cwd":"/r/widget-pr-12"},
    {"name":"widget-login-builder","pane_id":"f","cwd":"/w/.cel/teams/login/wt/widget-login-builder"},
    {"name":"widget-login-qa","pane_id":"g","cwd":"/w/.cel/teams/login"},
    {"name":"","pane_id":"h","cwd":"/tmp"},
    {"name":"x","pane_id":"rex/s/b","backend":"rex","role":"reviewer","cwd":"/r"}]}}'
  assert_eq "$(budget_counts "$rows")" '{"total":8,"products":2,"reviewers":2,"members":2,"core":1,"other":1,"helpers":5}'
  rm -rf "$T"
}
# A PRODUCT'S LEAD is one standing agent per product, like the product's
# own: never counted against the helper budget, by name (herdr) or by role
# (a Rex receipt), so eight products' leads cannot crowd out the reviewers.
test_budget_does_not_count_a_products_lead() {
  _bud
  local rows
  rows='{"result":{"agents":[
    {"name":"atlas-orch","pane_id":"a","cwd":"/w/products/atlas"},
    {"name":"atlas-lead","pane_id":"b","cwd":"/w/.cel/products/atlas/lead"},
    {"name":"x","pane_id":"rex/s/b","backend":"rex","role":"lead","cwd":"/w/.cel/products/shop/lead"},
    {"name":"atlas-pr-3-review","pane_id":"c","cwd":"/r/atlas-pr-3"}]}}'
  assert_eq "$(budget_counts "$rows")" '{"total":4,"products":3,"reviewers":1,"members":0,"core":0,"other":0,"helpers":1}'
  rm -rf "$T"
}

test_cel_budget_prints_counts_against_limits() {
  _bud; _roster core widget-orch /w/.cel/teams/login
  local out old err rc=0 orc=0
  out="$("$CEL_ROOT/bin/cel" box budget)"
  assert_contains "$out" "helpers       1 of 8"
  assert_contains "$out" "live agents   3  (product 1, core 1: shown, not counted)"
  assert_contains "$out" "team members  1 of 4"
  assert_contains "$out" "memory        admits"
  # the old spelling: the same stdout, and its new name once on stderr
  old="$("$CEL_ROOT/bin/cel" budget 2>"$T/err")"
  err="$(cat "$T/err")"
  assert_eq "$old" "$out"
  assert_eq "$err" "cel budget is now cel box budget (old name works until v0.7)"
  # and its one-day name, cel host budget
  old="$("$CEL_ROOT/bin/cel" host budget 2>"$T/err")"
  assert_eq "$old" "$out"
  assert_eq "$(cat "$T/err")" "cel host is now cel box (old name works until v0.7)"
  out="$("$CEL_ROOT/bin/cel" box budget --json)"
  assert_eq "$(jq -r '[.live.total, .live.helpers, .limits.max_live_agents, .live.members, .memory.admit] | @tsv' <<< "$out")" $'3\t1\t8\t1\ttrue'
  assert_eq "$("$CEL_ROOT/bin/cel" budget --json 2>/dev/null)" "$out"
  touch "$T/herdr-down"
  assert_fails "$CEL_ROOT/bin/cel" box budget
  # and the same refusal, exit code included
  "$CEL_ROOT/bin/cel" box budget >/dev/null 2>&1 || rc=$?
  "$CEL_ROOT/bin/cel" budget >/dev/null 2>&1 || orc=$?
  assert_eq "$orc" "$rc"
  rm -rf "$T"
}

# Reserved members that have not launched yet count too (cel team add passes
# them as --pending N, the flag anywhere after the kind).
test_budget_counts_pending_reserved_members() {
  _bud; _roster widget-orch /w/.cel/teams/login
  local out rc=0
  assert_eq "$(budget_admit team-member --pending 2 >/dev/null; echo $?)" 0
  out="$(budget_admit team-member --pending 3)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "4 team members live (3 reserved, not launched yet), the limit is 4"
  rc=0; out="$(budget_admit team-member "$(cat "$T/roster.json")" --pending=7)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "8 helper agents live (7 reserved, not launched yet), the limit is 8"
  rc=0; out="$(budget_admit team-member --pending lots)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "--pending wants a count"
  assert_eq "$(budget_admit team-member --pending 08 >/dev/null; echo $?)" 1
  rm -rf "$T"
}
