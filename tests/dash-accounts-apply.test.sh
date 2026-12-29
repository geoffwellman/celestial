# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/dash-app-helpers.sh"

# THE POOLS' WRITES ARE NEVER ENDED BY THE SERVER (b334). cel's apply, its question (the dry run) and a save are jobs of the dashboard: the
# page waits up to a limit, and past it is told so. A stand-in cel stands in for the list and the apply on a scaled clock: a minute on the
# box is a tenth of a second here (CEL_SLOW_SECS), and the page's wait is set short by the same ratio (CEL_DASH_APPLY_LIMIT_MS and
# CEL_DASH_APPLY_PLAN_LIMIT_MS). Every write it runs writes a "started", then a "finished" or a "killed" line in the trail beside it.

# the stand-in cel for these tests: the pools' writes take $CEL_SLOW_SECS, and the trail says each start, finish and kill. The trail is
# beside the bin folder, so the dashboard need not know where it is.
_daa_cel() {
  printf '#!/usr/bin/env bash\n'
  printf 'trail="$(dirname "$0")/../trail"\n'
  printf 'case "$*" in\n'
  printf "  'gateway pools --apply --json'|'gateway pools --apply --dry-run --json'|'gateway pools set --json')\n"
  printf '    input="$(cat)"\n'
  printf '    echo "started $*" >>"$trail"\n'
  printf '    trap '"'"'echo "killed $*" >>"$trail"; exit 143'"'"' TERM\n'
  printf '    sleep "$CEL_SLOW_SECS" & wait $!\n'
  printf '    out="$(printf %%s "$input" | "%s" "%s" "$@")"; rc=$?\n' "$DA_NODE" "$CEL_ROOT/tests/lib/accounts-cel-standin.mjs"
  printf '    echo "finished $*" >>"$trail"\n'
  printf '    printf %%s "$out"; exit $rc ;;\n'
  printf 'esac\n'
  printf 'exec "%s" "%s" "$@" <&0\n' "$DA_NODE" "$CEL_ROOT/tests/lib/accounts-cel-standin.mjs"
}

# the dashboard, its pools saved (the stand-in is the owner's box with a draft to apply), and then the slow stand-in in place
_daa_boot() { # <scaled seconds of each write> <page wait for an apply, ms> <page wait for a question, ms>
  export CEL_SLOW_SECS="$1"
  export CEL_DASH_APPLY_LIMIT_MS="$2" CEL_DASH_APPLY_PLAN_LIMIT_MS="$3"
  _da_boot || return 1
  _da_acc_standin
  local tok draft
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  draft='{"pools":{"work":["a21332","51ac05","fa863d"],"personal":["61e9a2","0a1b2c"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal"}}'
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  _daa_cel | _dash_stub cel
  : >"$T/trail"
}
_daa_tok() { curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken; }
# the trail's line for a write, once it has one (up to ~6 s): finished, killed, or nothing
_daa_wait_finished() { local i; for i in $(seq 1 60); do grep -q "^finished $1\$" "$T/trail" && return 0; sleep 0.1; done; return 1; }
_daa_count() { grep -c "^started $1\$" "$T/trail"; }

# THE SAME APPLY, ON THE LIMIT: a list that outlasts the page's wait is not ended. The page is told at its limit that cel was not ended
# and what cel says the state is; the apply goes on and its own answer is kept where the page reads it (the feed's write.last).
test_dash_accounts_apply_past_the_page_wait_is_not_ended_and_its_answer_is_kept() {
  _daa_boot 0.6 300 300 || return 1
  local tok body status
  tok="$(_daa_tok)"
  status="$(_da_pl_post /api/v2/accounts/apply "" "$tok")"
  body="$(cat "$T/body")"
  assert_eq "$status" 202 || { echo "$body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.running, .kind, .not_ended, .state]' <<<"$body")" \
    '[true,"apply",true,{"applied":false,"applying_cut":false,"undo_in_progress":false}]' || { _da_down; return 1; }
  _daa_wait_finished "gateway pools --apply --json" || { echo "the apply never finished: $(cat "$T/trail")"; _da_down; return 1; }
  assert_eq "$(grep -c '^killed' "$T/trail")" 0 || { _da_down; return 1; }
  assert_eq "$(jq -c .applied "$T/home/accounts-gateway.json")" true || { _da_down; return 1; }
  # the feed says the apply ended, and cel's own answer is there for the page
  local feed
  for _ in $(seq 1 30); do
    feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    [ "$(jq -r '.write.running' <<<"$feed")" = null ] && break; sleep 0.2
  done
  assert_eq "$(jq -c '[.write.running, .write.last.kind, .write.last.code, (.write.last.text | fromjson | .applied)]' <<<"$feed")" \
    '[null,"apply",200,true]' || { echo "$feed" | head -c 600; _da_down; return 1; }
  _da_down
}

# THE PRESS THAT IS NOT ENDED, AND A SECOND ONE: a write cel runs is never started twice. A second apply while one runs is answered with
# the running one and starts nothing (the trail counts one start).
test_dash_accounts_second_apply_while_one_runs_starts_no_other() {
  _daa_boot 0.6 300 300 || return 1
  local tok first second
  tok="$(_daa_tok)"
  first="$(_da_pl_post /api/v2/accounts/apply "" "$tok")"
  assert_eq "$first" 202 || { _da_down; return 1; }
  second="$(_da_pl_post /api/v2/accounts/apply "" "$tok")"
  assert_eq "$second" 409 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.running, .kind]' "$T/body")" '[true,"apply"]' || { _da_down; return 1; }
  _daa_wait_finished "gateway pools --apply --json" || { _da_down; return 1; }
  assert_eq "$(_daa_count "gateway pools --apply --json")" 1 || { cat "$T/trail"; _da_down; return 1; }
  _da_down
}

# A BROWSER THAT LEAVES: the page's request is dropped before the page's wait ends. cel goes on, and nothing kills it.
test_dash_accounts_apply_goes_on_when_the_browser_leaves() {
  _daa_boot 0.6 300 300 || return 1
  local tok
  tok="$(_daa_tok)"
  curl -s -m 0.1 -o /dev/null -X POST -H 'content-type: application/json' -H "x-cel-csrf: $tok" --data-binary '' \
    "http://127.0.0.1:$DASH_PORT/api/v2/accounts/apply" || true
  _daa_wait_finished "gateway pools --apply --json" || { echo "cel did not finish: $(cat "$T/trail")"; _da_down; return 1; }
  assert_eq "$(grep -c '^killed' "$T/trail")" 0 || { _da_down; return 1; }
  assert_eq "$(jq -c .applied "$T/home/accounts-gateway.json")" true || { _da_down; return 1; }
  _da_down
}

# A SAVE THAT RUNS LONG IS NOT CUT EITHER (a save on an applied box runs the apply inside it): past the page's wait it is told so, and
# cel's answer is kept.
test_dash_accounts_save_past_the_page_wait_is_not_ended() {
  _daa_boot 0.6 300 300 || return 1
  local tok draft status feed
  tok="$(_daa_tok)"
  draft='{"pools":{"work":["a21332","51ac05"],"personal":["61e9a2","fa863d"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal"}}'
  status="$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")"
  assert_eq "$status" 202 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.running, .kind]' "$T/body")" '[true,"save"]' || { _da_down; return 1; }
  _daa_wait_finished "gateway pools set --json" || { _da_down; return 1; }
  assert_eq "$(grep -c '^killed' "$T/trail")" 0 || { _da_down; return 1; }
  for _ in $(seq 1 30); do
    feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    [ "$(jq -r '.write.running' <<<"$feed")" = null ] && break; sleep 0.2
  done
  assert_eq "$(jq -c '[.write.last.kind, .write.last.code, (.write.last.text | fromjson | .saved)]' <<<"$feed")" '["save",200,true]' || { _da_down; return 1; }
  _da_down
}

# THE QUESTION THAT RUNS LONG: past its own wait it says that cel is still at the list, and nothing is changed.
test_dash_accounts_question_past_its_wait_says_so_and_changes_nothing() {
  _daa_boot 0.6 300 300 || return 1
  local tok status
  tok="$(_daa_tok)"
  status="$(_da_pl_post /api/v2/accounts/apply-plan "" "$tok")"
  assert_eq "$status" 202 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.running, .kind, .not_ended]' "$T/body")" '[true,"plan",true]' || { _da_down; return 1; }
  _daa_wait_finished "gateway pools --apply --dry-run --json" || { _da_down; return 1; }
  assert_eq "$(jq -c .applied "$T/home/accounts-gateway.json")" false || { _da_down; return 1; }
  _da_down
}

# A DASHBOARD RESTART IN THE MIDDLE OF AN APPLY: the restart ends the dashboard's processes, cel's apply with them (the service's whole
# control group), and the page then reads cel's state and never shows the apply as done. The trail shows it was killed by the restart.
test_dash_accounts_restart_in_the_middle_of_an_apply_leaves_it_cut_and_unknown_to_a_fresh_page() {
  _daa_boot 0.6 300 300 || return 1
  local tok cfg feed
  tok="$(_daa_tok)"
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 202 || { cat "$T/body"; _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  for _ in $(seq 1 30); do grep -q '^killed' "$T/trail" && break; sleep 0.1; done
  assert_eq "$(grep -c "^killed gateway pools --apply --json$" "$T/trail")" 1 || { cat "$T/trail"; _da_down; return 1; }
  cfg="{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[],\"build\":\"v9.9.9 abc1234\"}"
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.restarted.log" "$cfg" "$T/bin:$PATH" || { _da_down; return 1; }
  for _ in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
  assert_eq "$(jq -c '[.write.running, .write.last, .applied]' <<<"$feed")" '[null,null,false]' || { _da_down; return 1; }
  assert_eq "$(jq -c .applied "$T/home/accounts-gateway.json")" false || { _da_down; return 1; }
  _da_down
}

# THE FEED SAYS WHEN THE POOLS' LOCK IS HELD, WHOEVER HOLDS IT (b334): an apply or an undo that this dashboard did not start (cel's own
# terminal, cel's undo) holds the lock too, and the page must not ask for a press while it runs.
test_dash_accounts_feed_says_the_pools_lock_is_held_whoever_holds_it() {
  export CEL_GATEWAY_STATE="$(mktemp -d)"
  _daa_boot 0.6 300 300 || { rm -rf "$CEL_GATEWAY_STATE"; return 1; }
  local feed fd
  feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
  assert_eq "$(jq -c '.write.locked' <<<"$feed")" false || { _da_down; return 1; }
  exec {fd}>"$CEL_GATEWAY_STATE/pools.lock"
  flock -x "$fd"
  feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
  assert_eq "$(jq -c '.write.locked' <<<"$feed")" true || { exec {fd}>&-; _da_down; return 1; }
  exec {fd}>&-
  feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
  assert_eq "$(jq -c '.write.locked' <<<"$feed")" false || { _da_down; return 1; }
  rm -rf "$CEL_GATEWAY_STATE"; unset CEL_GATEWAY_STATE
  _da_down
}

# A QUESTION DOES NOT REPLACE THE LAST CHANGE (b334 round): the feed keeps an apply's answer apart from the dry run that came after it, so a
# later page still shows what the owner must restart for.
test_dash_accounts_a_question_does_not_replace_the_last_change() {
  _daa_boot 0.6 300000 300000 || return 1
  local tok feed
  tok="$(_daa_tok)"
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/apply-plan "" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  feed="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
  assert_eq "$(jq -c '[.write.last.kind, .write.question.kind]' <<<"$feed")" '["apply","plan"]' || { _da_down; return 1; }
  _da_down
}
