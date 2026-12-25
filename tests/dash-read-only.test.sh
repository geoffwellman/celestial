# shellcheck shell=bash
# A repo the workspace only reads (repos[].read_only) shows nowhere on the dashboard: none of its PRs, calls, cards, backlog
# links or counts, and Land all refuses one. The server runs for real over a workspace with a writable repo and a read-only
# one; the fake gh answers per repo, and the server's repo list is the one lib/dash.sh gives it.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/dash-boot.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/ports.sh"
rt_fixture_install  # `cel decide` is the Rust runtime (lib/rt.sh)

RO_CTX="The client's infrastructure change touches the shared build and the widget release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, the release slips."
RO_HEAD_CI="$(printf 'c%.0s' {1..40})"
RO_HEAD_WG="$(printf 'd%.0s' {1..40})"
RO_BASE="$(printf 'e%.0s' {1..40})"

_ro_ago() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }

_ro_boot() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha/.cel/checkpoint" "$T/bundle" "$T/inbox" "$T/home" "$T/state"
  local m1 c1
  m1="$(_ro_ago 7200)"; c1="$(_ro_ago 43200)"
  cat >"$T/alpha/workspace.yaml" <<EOF
name: alpha
repos:
  - name: widget
    url: git@github.com:alpha/widget.git
  - name: client-infra
    url: git@github.com:alpha/client-infra.git
    read_only: true
EOF
  # gh logs its argv and answers the PR lists of each repo: a read-only repo has an open PR and a merged one, as a writable one does
  cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/gh.log"
case "\$*" in
  *--repo\ alpha/client-infra\ *--state\ open*) printf '%s' '[{"number":31,"title":"client change","url":"https://example.invalid/pr/31","headRefName":"fixture-client-open","headRefOid":"$RO_HEAD_CI","mergeable":"MERGEABLE","reviewDecision":"REVIEW_REQUIRED","updatedAt":"$m1","isDraft":false,"statusCheckRollup":[{"name":"suite","status":"COMPLETED","conclusion":"SUCCESS"}],"body":"client"}]' ;;
  *--repo\ alpha/client-infra\ *--state\ merged*) printf '%s' '[{"number":30,"title":"client merged","url":"https://example.invalid/pr/30","headRefName":"fixture-client-merged","createdAt":"$c1","mergedAt":"$m1"}]' ;;
  *--repo\ alpha/widget\ *--state\ open*) printf '%s' '[{"number":12,"title":"widget change","url":"https://example.invalid/pr/12","headRefName":"fixture-widget-open","headRefOid":"$RO_HEAD_WG","mergeable":"MERGEABLE","reviewDecision":"REVIEW_REQUIRED","updatedAt":"$m1","isDraft":false,"statusCheckRollup":[{"name":"suite","status":"COMPLETED","conclusion":"SUCCESS"}],"body":"widget"}]' ;;
  *--repo\ alpha/widget\ *--state\ merged*) printf '%s' '[{"number":11,"title":"widget merged","url":"https://example.invalid/pr/11","headRefName":"fixture-widget-merged","createdAt":"$c1","mergedAt":"$m1"}]' ;;
  *) printf '[]' ;;
esac
EOF
  # cel itself, except the reads that would touch the box's live accounts and services, which answer from here
  cat >"$T/bin/cel" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/cel.log"
if [ "\$1" = fleet ]; then printf '%s' '{"workspaces":[{"name":"alpha","units":[{"name":"widget","mode":"solo","repos":["widget","client-infra"],"solo_worktrees":1}],"orchestrators":[{"name":"widget-orch","ws":"alpha","product":"widget","model":"gw/claude-opus","since":1795000000,"unread":0}]}],"box":{"total_mb":8192,"used_pct":40,"agents_rss_mb":1024}}'; exit 0; fi
if [ "\$1 \$2" = "pr approvals" ]; then printf '[]'; exit 0; fi
if [ "\$1" = quota ]; then printf '%s' '{"subscriptions":[]}'; exit 0; fi
if [ "\$1" = services ] || [ "\$1" = serve ]; then printf '[]'; exit 0; fi
if [ "\$1" = backlog ]; then printf '%s' '[{"id":"b1","product":"widget","title":"widget item","status":"building","rank":1,"prs":[{"repo":"client-infra","number":31},{"repo":"widget","number":12}],"verdict":{"result":"approved","by":"reviewer-a","at":"'"$m1"'","heads":{"client-infra#31":"'"$RO_HEAD_CI"'","widget#12":"'"$RO_HEAD_WG"'"},"note":"checked","evidence":[{"path":"repos/client-infra/review.md","sha256":"'"$RO_HEAD_CI"'"},{"path":"notes/widget.md","sha256":"'"$RO_HEAD_WG"'"}]}}]'; exit 0; fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[],\"workspaces\":[],\"panes\":[]}}'" > "$T/bin/herdr"
  chmod +x "$T/bin/gh" "$T/bin/cel" "$T/bin/herdr"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  bundle: {path: "%s/bundle"}\n' "$T" "$T" > "$T/registry.yaml"
  printf 'name: bundle\n' > "$T/bundle/workspace.yaml"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_REVIEW_DIR="$T/reviews" CEL_REX_STATE="$T/rex"
  export CEL_SAMPLES_FILE="$T/state/samples.jsonl" CEL_DASH_STATE_DIR="$T/state" CEL_DASH_CEL="$T/bin/cel"
  : > "$T/state/samples.jsonl"
  # one call per repo, filed now: the writable repo's and the read-only repo's
  local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq -nc --arg at "$now" --arg h "$RO_HEAD_CI" --arg b "$RO_BASE" '{kind: "call", id: ("client-infra#31@" + $h), at: $at, repo: "client-infra", pr: 31, head: $h, base: "main", base_sha: $b, call: "ask", score: 30, floors: [], mode: "record", rules: "r5"}' >> "$T/alpha/.cel/checkpoint/widget.jsonl"
  jq -nc --arg at "$now" --arg h "$RO_HEAD_WG" --arg b "$RO_BASE" '{kind: "call", id: ("widget#12@" + $h), at: $at, repo: "widget", pr: 12, head: $h, base: "main", base_sha: $b, call: "ask", score: 30, floors: [], mode: "record", rules: "r5"}' >> "$T/alpha/.cel/checkpoint/widget.jsonl"
  # the risk cards the checkpoint filed: one for each PR, each naming its PR
  CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$RO_CTX" \
    --title "Risk check: client-infra#31 at ${RO_HEAD_CI:0:12}" --option "land::merge it" --option "ask::ask first" --recommend 2 \
    --pr client-infra#31 --group-key checkpoint-labels:widget >/dev/null 2>&1
  CEL_INBOX_ME=alpha-orch "$CEL_ROOT/bin/cel" decide ask --workspace alpha --context "$RO_CTX" \
    --title "Risk check: widget#12 at ${RO_HEAD_WG:0:12}" --option "land::merge it" --option "ask::ask first" --recommend 2 \
    --pr widget#12 --group-key checkpoint-labels:widget >/dev/null 2>&1
  # the server's repo list is lib/dash.sh's, so the read-only repo is filtered by the code that builds the real config
  local cfg
  cfg="$(bash -c ". \"$CEL_ROOT/lib/common.sh\" && . \"$CEL_ROOT/lib/dash.sh\" && _dash_ws_config \"$T/alpha\"")"
  cfg="$(jq -c '. + {host: "127.0.0.1", port: 0}' <<< "$cfg")"
  trap '_ro_down' EXIT
  _dash_launch "$T/dash.log" "$cfg" "$T/bin:$PATH" || return 1
  local i; for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  TOKEN="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
}

_ro_down() {
  _dash_stop_group "${DASH_PID:-}"
  DASH_PID=""; if [ -n "${T:-}" ]; then rm -rf "$T"; fi; T=""; trap - EXIT
}

# A feed's answer once it has read every repo: a feed still reading names what it waits for, so the ask is made again
_ro_feed() { # <feed path> -> the JSON
  local i out=""
  for i in $(seq 1 40); do
    out="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/$1")" || out=""
    if [ -n "$out" ] && ! printf '%s' "$out" | jq -e '((.loading // []) | length) > 0' >/dev/null 2>&1; then break; fi
    sleep 0.5
  done
  printf '%s' "$out"
}

test_read_only_repo_is_in_no_pull_request_feed() {
  _ro_boot
  local f h p
  f="$(_ro_feed fleet)"
  assert_eq "$(printf '%s' "$f" | jq -c '[.prs[].repo] | unique')" '["widget"]' || { _ro_down; return 1; }
  h="$(_ro_feed home)"
  assert_eq "$(printf '%s' "$h" | jq -c '[.prs[].repo] | unique')" '["widget"]' || { _ro_down; return 1; }
  assert_eq "$(printf '%s' "$h" | jq -r '.products[] | select(.name == "widget") | .prs.open')" "1" || { _ro_down; return 1; }
  p="$(_ro_feed pulls)"
  assert_eq "$(printf '%s' "$p" | jq -c '[.prs[].repo] | unique')" '["widget"]' || { _ro_down; return 1; }
  _ro_down
}

test_read_only_repo_is_in_no_merge_stuck_or_activity_feed() {
  _ro_boot
  local feed out
  for feed in 'merges?days=14' 'activity?limit=50' 'stuck' 'cycle' 'heat'; do
    out="$(_ro_feed "$feed")"
    case "$out" in *client-infra*) printf '%s names the read-only repo: %s\n' "$feed" "$out"; _ro_down; return 1 ;; esac
  done
  out="$(_ro_feed 'activity?limit=50')"
  assert_contains "$out" "widget merged" || { _ro_down; return 1; }
  _ro_down
}

test_read_only_repo_is_in_no_risk_call_decision_or_rail_count() {
  _ro_boot
  local c d s
  c="$(_ro_feed checkpoint)"
  assert_eq "$(printf '%s' "$c" | jq -c '[.calls[].repo] | unique')" '["widget"]' || { _ro_down; return 1; }
  assert_eq "$(printf '%s' "$c" | jq -r '.products[] | select(.product == "widget") | .calls')" "1" || { _ro_down; return 1; }
  d="$(_ro_feed decisions)"
  assert_eq "$(printf '%s' "$d" | jq -r '[.items[].title] | map(select(test("Risk check"))) | join("|")')" "Risk check: widget#12 at ${RO_HEAD_WG:0:12}" || { _ro_down; return 1; }
  s="$(_ro_feed 'shell?ws=alpha')"
  assert_eq "$(printf '%s' "$s" | jq -r '.counts.risk')" "1" || { _ro_down; return 1; }
  _ro_down
}

# the item's own part (b275: the first answer and the lists hold no PRs) shows its linked PRs, verdict heads and evidence without
# the read-only repo; and no list or search part names that repo at all, as a row or in words
test_read_only_repo_is_in_no_backlog_link() {
  _ro_boot
  local item parts
  item="$(_ro_feed 'backlog/item?ws=alpha&product=widget&id=b1')"
  assert_eq "$(printf '%s' "$item" | jq -c '[.item.prs[].repo] | unique')" '["widget"]' || { _ro_down; return 1; }
  assert_eq "$(printf '%s' "$item" | jq -c '[.item.verdict.heads | keys[]]')" '["widget#12"]' || { _ro_down; return 1; }
  assert_eq "$(printf '%s' "$item" | jq -c '[.item.verdict.evidence[].path]')" '["notes/widget.md"]' || { _ro_down; return 1; }
  parts="$(_ro_feed 'backlog?ws=alpha')$(_ro_feed 'backlog/list?ws=alpha&part=all')$(_ro_feed 'backlog/list?ws=alpha&part=done')$(_ro_feed 'backlog/list?ws=alpha&part=archived')$(_ro_feed 'backlog/list?ws=alpha&part=week')$(_ro_feed 'backlog/search?ws=alpha&q=widget')"
  case "$parts" in *client-infra*) printf 'a list or search part names the read-only repo: %s\n' "$parts" | cut -c1-400; _ro_down; return 1 ;; esac
  _ro_down
}

# Land all names a PR the page showed; one in a read-only repo is refused by name, and no landing starts
test_land_all_refuses_a_read_only_repos_pr() {
  _ro_boot
  local body out code
  body='{"prs":[{"ws":"alpha","repo":"client-infra","number":31}]}'
  out="$(curl -s -m 20 -o "$T/act.out" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $TOKEN" -d "$body" "http://127.0.0.1:$DASH_PORT/api/actions/land-all")"
  assert_eq "$out" "400" || { cat "$T/act.out"; _ro_down; return 1; }
  assert_contains "$(cat "$T/act.out")" "client-infra is read_only in workspace.yaml" || { _ro_down; return 1; }
  if grep -q 'pr land' "$T/cel.log" 2>/dev/null; then printf 'a landing started for a read-only PR\n'; _ro_down; return 1; fi
  _ro_down
}
