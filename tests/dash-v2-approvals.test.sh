# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/dash-v2-helpers.sh"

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

test_v2_a_linked_pr_with_no_url_from_cel_gets_its_forge_address() {
  _v2_boot; _v2_links_fixture
  _v2_wait_for 10 _v2_links_ready || { echo "no forge links"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'backlog?ws=all')" | jq -c '[.items[] | [.ws, .prs[0].url]] | sort')" \
    '[["alpha","https://github.com/alpha/widget/pull/7"],["bundle","https://forge.example.invalid/team/tool/pulls/7"]]' || { _v2_down; return 1; }
  _v2_down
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
