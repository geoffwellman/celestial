# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# THE REVIEW SWEEP (rust/crates/cel-steward/src/steps/review.rs), run as `cel
# steward --step review_sweep` against a fixture box. gh is a PATH stub over
# one file per repo, $SP_FX/gh/<owner>__<repo>.json: every open PR as gh `pr
# list --json` gives it (the full field set, author.login included). `gh pr
# list --repo <owner>/<repo> --author <a> ...` answers that file's PRs by
# author.login == <a> (`@me` is $GH_ME, else `me`; no file is `[]`), and
# fails for a repo with $SP_FX/gh/<owner>__<repo>.fail. Every call is logged
# with its GH_TOKEN to $T/gh.log. herdr answers `agent list` with
# $T/roster.json (fails without one) and logs every call to $T/herdr.argv.
#   alpha (Linear): product bundle = widget (WG, alias OLDWG) + slots (WGT,
#                   owned by lane ui); product lone = gadget (OT), manual
_rv_box() {
  sp_setup || return 1
  local a="$SP_FX/alpha"
  mkdir -p "$a/repos/widget" "$a/repos/gadget" "$a/repos/slots" "$a/products/bundle" \
    "$a/.cel/solo/bundle/lane-ui" "$SP_FX/gh"
  printf 'workspaces:\n  alpha: {path: "%s"}\n' "$a" > "$CEL_REGISTRY"
  cat > "$a/workspace.yaml" <<'YAML'
name: alpha
tickets: {system: linear, trigger_state: Ready}
products:
  - {name: bundle, repos: [widget, slots], orchestrator: auto}
  - {name: lone, repos: [gadget], orchestrator: manual}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG, prefix_aliases: [OLDWG], linear_team: ALPHA}
  - {name: gadget, url: "git@github.com:someone/gadget.git", prefix: OT, linear_team: ALPHA}
  - {name: slots, url: "https://github.com/someone/slots", prefix: WGT, lane: ui}
YAML
  cat > "$T/bin/gh" <<SH
#!/usr/bin/env bash
printf '%s|GH_TOKEN=%s\n' "\$*" "\${GH_TOKEN-<unset>}" >> "$T/gh.log"
[ "\$1 \$2" != "api graphql" ] || exec "$T/gh-fixture" "\$@"
if [ "\$1 \$2" = "auth token" ]; then [ "\${4:-}" = acct-b ] && { echo tok-b; exit 0; }; exit 1; fi
repo="" author=""
while [ \$# -gt 0 ]; do
  case "\$1" in --repo) repo="\$2" ;; --author) author="\$2" ;; esac
  shift
done
[ "\$author" != @me ] || author="\${GH_ME:-me}"
f="$SP_FX/gh/\${repo/\//__}"
[ ! -e "\$f.fail" ] || { echo "gh: HTTP 502" >&2; exit 1; }
if [ -f "\$f.json" ]; then jq -c --arg a "\$author" 'map(select(.author.login == \$a))' "\$f.json"; else echo '[]'; fi
SH
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/herdr.argv"
case "\$1 \$2" in
  "agent list") if [ -f "$T/roster.json" ]; then cat "$T/roster.json"; else exit 1; fi ;;
  "workspace list") echo '{"result":{"workspaces":[]}}' ;;
  *) echo '{}' ;;
esac
SH
  chmod +x "$T/bin/gh" "$T/bin/herdr"
  : > "$T/gh.log"; : > "$T/herdr.argv"
  _rv_roster '{"name":"bundle-orch","agent_status":"idle","pane_id":"w:p2","cwd":"/elsewhere"}'
}
_rv_roster() { # <agent-json>... -> the roster herdr answers
  local IFS=,; printf '{"result":{"agents":[%s]}}' "$*" > "$T/roster.json"
}
_rv_lane_up() {
  _rv_roster '{"name":"bundle-orch","agent_status":"idle","pane_id":"w:p2","cwd":"/elsewhere"}' \
    "{\"name\":\"bundle-ui\",\"agent_status\":\"idle\",\"pane_id\":\"w:p3\",\"cwd\":\"$SP_FX/alpha/.cel/solo/bundle/lane-ui\"}"
}
# One PR as gh lists it: <num> <branch> <head> <reviewDecision> <failing 0|1>
# [reviews-json] [labels-json] [draft]. Without reviews, a decision is a review
# of that kind at the head; createdAt is RV_CREATED, else long ago; the author
# is RV_AUTHOR, else `me`.
_rv_pr() {
  jq -nc --argjson n "$1" --arg b "$2" --arg h "$3" --arg d "$4" --argjson f "$5" \
    --argjson r "${6:-null}" --argjson l "${7:-[]}" --argjson dr "${8:-false}" \
    --arg c "${RV_CREATED:-2020-01-01T00:00:00Z}" --arg a "${RV_AUTHOR:-me}" '
    {number: $n, state: "OPEN", headRefOid: $h, headRefName: $b, baseRefName: "main",
     author: {login: $a}, isDraft: $dr, mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
     mergedAt: null, closedAt: null, url: "https://github.com/x/y/pull/\($n)", labels: $l,
     createdAt: $c, reviewDecision: $d,
     statusCheckRollup: (if $f == 1 then [{conclusion: "FAILURE"}] else [{conclusion: "SUCCESS"}] end),
     reviews: (if $r != null then $r elif $d == "" then []
               else [{state: $d, submittedAt: "2020-01-02T00:00:00Z", commit: {oid: $h}}] end)}'
}
_rv_rev() { # <state> <submittedAt> <commit> -> one review
  jq -nc --arg s "$1" --arg t "$2" --arg o "$3" '{state: $s, submittedAt: $t, commit: {oid: $o}}'
}
_rv_list() { # <owner/repo> <pr-json>... -> every open PR gh lists for it
  local r="${1/\//__}"; shift
  local IFS=,; printf '[%s]' "$*" > "$SP_FX/gh/$r.json"
}
_rv() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step review_sweep; }
_rv_mail() { cmd_inbox read --for "${1:-bundle-orch}" --workspace "${2:-alpha}" --all 2>/dev/null; }
# Every steward mail, "<to> <message>" a line, oldest first.
_rv_sent() { jq -r 'select(.from == "steward") | "\(.to) \(.message)"' "$CEL_INBOX_DIR/${1:-alpha}.jsonl" 2>/dev/null; }
_rv_state() { cat "$CEL_STEWARD_STATE" 2>/dev/null; }
_decision_card() { # <ws> <id> <prs-json>: an open owner decision, as `cel decide ask` records it
  jq -nc --arg id "$2" --argjson prs "$3" '{id: $id, ts: "2020-01-01T00:00:00+00:00", to: "owner", from: "bundle-orch",
    asker: "bundle-orch", kind: "decision", title: ("top up the review bot account " + $id), options: [], context: "x", blocks: "", prs: $prs}'
}

# --- who is told ---------------------------------------------------------------
# A repo in a declared product has no orchestrator of its own, so the nudge
# goes to the product's orchestrator.
test_review_sweep_nudges_the_products_orchestrator() {
  _rv_box || { sp_teardown; return 1; }
  _rv_list someone/widget "$(_rv_pr 7 WG-1-x h7 APPROVED 0)"
  _rv >/dev/null 2>&1
  # mail to the PRODUCT's mailbox, never the member repo's
  assert_contains "$(_rv_mail)" "PR #7 on widget is APPROVED" || { sp_teardown; return 1; }
  assert_eq "$(cmd_inbox count --for widget-orch --workspace alpha)" "0" || { sp_teardown; return 1; }
  sp_teardown
}

# A PRODUCT HAS NO WORKERS. Its red or changes-requested PR goes to its own
# agent as a fix-it-on-the-branch finding: no worker lookup on the branch, and
# no "get a worker" or "restart the worker" remedy it cannot follow - even with
# an idle pane standing in some checkout of that branch.
test_review_sweep_routes_a_red_pr_to_its_agent_without_worker_remedies() {
  _rv_box || { sp_teardown; return 1; }
  mkdir -p "$T/wt"
  _rv_roster '{"name":"bundle-orch","agent_status":"idle","pane_id":"w:p2"}' \
    "{\"name\":\"old-worker\",\"agent_status\":\"idle\",\"pane_id\":\"w:p3\",\"cwd\":\"$T/wt\"}"
  _rv_list someone/widget "$(_rv_pr 7 WG-1-x h7 "" 1)" "$(_rv_pr 8 WG-2-y h8 CHANGES_REQUESTED 0)"
  _rv >/dev/null 2>&1
  local mail; mail="$(_rv_mail)"
  assert_contains "$mail" "PR #7 on widget has FAILING checks on WG-1-x - a red gate is a finding: fix it on the branch and push." || { sp_teardown; return 1; }
  assert_contains "$mail" "PR #8 on widget has changes requested at its current head - address them on WG-2-y, push, and ask its reviewer to re-review" || { sp_teardown; return 1; }
  case "$mail" in *worker*|*delegate*|*nobody*) echo "worker remedy mailed to a product: $mail"; sp_teardown; return 1 ;; esac
  # nobody's pane was read to decide who stands on the branch
  if grep -q '^agent read' "$T/herdr.argv"; then echo "review sweep read a worker pane"; sp_teardown; return 1; fi
  sp_teardown
}

# The steward never types into an orchestrator pane: every nudge is mail, and
# a second tick inside the window sends none of them again.
test_review_sweep_nudges_are_mail_with_zero_prompts_and_stay_rate_limited() {
  _rv_box || { sp_teardown; return 1; }
  printf '%s' '[{"number":9,"headRefName":"WG-3-z","reviewDecision":"","isDraft":false,"statusCheckRollup":[{"conclusion":"FAILURE"}],"createdAt":"2020-01-01T00:00:00Z"}]' > "$T/nine"
  _rv_list someone/widget "$(_rv_pr 7 WG-1-x h7 APPROVED 0)" "$(_rv_pr 8 WG-2-y h8 CHANGES_REQUESTED 0)" \
    "$(jq -c '.[0] + {author: {login: "me"}}' "$T/nine")" "$(_rv_pr 10 noticket h10 "" 0)"
  _rv >/dev/null 2>&1
  assert_eq "$(grep -c '^agent prompt' "$T/herdr.argv" || true)" "0" || { sp_teardown; return 1; }
  local mail n; mail="$(_rv_mail)"
  for n in 7 8 9 10; do assert_contains "$mail" "PR #$n on widget" || { sp_teardown; return 1; }; done
  n="$(cmd_inbox count --for bundle-orch --workspace alpha)"
  _rv >/dev/null 2>&1
  assert_eq "$(cmd_inbox count --for bundle-orch --workspace alpha)" "$n" || { sp_teardown; return 1; }
  sp_teardown
}

# One tick, two workspaces, two identities: alpha acts as acct-b; beta
# declares nothing and keeps the active account. The token set for alpha's
# listing must not bleed into beta's: each account's one query carries only
# its own repos, under its own token.
test_review_sweep_uses_each_workspaces_own_account_without_bleed() {
  _rv_box || { sp_teardown; return 1; }
  printf 'github:\n  user: acct-b\n' >> "$SP_FX/alpha/workspace.yaml"
  mkdir -p "$SP_FX/beta/repos/gizmo"
  printf 'name: beta\nrepos:\n  - {name: gizmo, url: "git@github.com:other/gizmo.git", prefix: OT}\n' > "$SP_FX/beta/workspace.yaml"
  printf '  beta: {path: "%s/beta"}\n' "$SP_FX" >> "$CEL_REGISTRY"
  _rv >/dev/null 2>&1
  local q; q="$(grep '^api graphql' "$T/gh.log")"
  assert_eq "$(printf '%s\n' "$q" | grep -c .)" 2 || { cat "$T/gh.log"; sp_teardown; return 1; }
  assert_contains "$(printf '%s\n' "$q" | grep 'repo:someone/')" "GH_TOKEN=tok-b" || { cat "$T/gh.log"; sp_teardown; return 1; }
  assert_contains "$(printf '%s\n' "$q" | grep 'repo:other/')" "GH_TOKEN=<unset>" || { sp_teardown; return 1; }
  assert_eq "$(printf '%s\n' "$q" | grep 'repo:other/' | grep -c 'someone\|tok-b' || true)" "0" || { sp_teardown; return 1; }
  sp_teardown
}

# --- what needs no action is not said ------------------------------------------
# A DRAFT IS LEFT ALONE - by every check, the unticketed-branch reminder
# included: #9 is unticketed, approved AND red, and not one word about it.
test_review_sweep_never_nudges_about_a_draft() {
  _rv_box || { sp_teardown; return 1; }
  _rv_list someone/widget "$(_rv_pr 8 experiment/no-ticket h8 "" 0)" \
    "$(_rv_pr 9 experiment/draft-no-ticket h9 APPROVED 1 '' '[]' true)"
  _rv >/dev/null 2>&1
  assert_contains "$(_rv_mail)" "PR #8 on widget (experiment/no-ticket) has no WG ticket" || { sp_teardown; return 1; }
  assert_eq "$(_rv_sent | grep -c '#9' || true)" "0" || { _rv_sent; sp_teardown; return 1; }
  assert_eq "$(grep -c '^agent prompt' "$T/herdr.argv" || true)" "0" || { sp_teardown; return 1; }
  sp_teardown
}

_cel96_sweep() { # <pr-json>...: CEL96_MAIL is what bundle-orch was sent
  _rv_box || return 1
  _rv_list someone/widget "$@"
  _rv >/dev/null 2>&1
  CEL96_MAIL="$(_rv_mail)"
}

test_cel96_a_superseded_or_held_pr_is_never_nudged() {
  _cel96_sweep "$(_rv_pr 41 WG-1-x h1 APPROVED 0 '' '[{"name":"superseded"}]')" \
    "$(_rv_pr 42 WG-2-y h2 CHANGES_REQUESTED 1 '' '[{"name":"Hold"}]')" \
    "$(_rv_pr 43 WG-3-z h3 APPROVED 0)" || { sp_teardown; return 1; }
  assert_eq "$(printf '%s' "$CEL96_MAIL" | grep -c '#41' || true)" "0" || { sp_teardown; return 1; }
  assert_eq "$(printf '%s' "$CEL96_MAIL" | grep -c '#42' || true)" "0" || { sp_teardown; return 1; }
  assert_contains "$CEL96_MAIL" "PR #43 on widget is APPROVED" || { sp_teardown; return 1; }
  sp_teardown
}

test_cel96_an_approval_of_an_old_head_is_not_approved() {
  _cel96_sweep "$(_rv_pr 41 WG-1-x new APPROVED 0 "[$(_rv_rev APPROVED 2020-01-02T00:00:00Z old)]")" || { sp_teardown; return 1; }
  assert_eq "$(printf '%s' "$CEL96_MAIL" | grep -c 'APPROVED' || true)" "0" || { sp_teardown; return 1; }
  sp_teardown
}

test_cel96_changes_requested_on_a_superseded_head_is_not_nagged() {
  # ana asked for changes on `old`; ben pushed `new`. The fix is on the branch.
  _cel96_sweep "$(_rv_pr 41 WG-1-x new CHANGES_REQUESTED 0 "[$(_rv_rev CHANGES_REQUESTED 2020-01-02T00:00:00Z old)]")" \
    "$(_rv_pr 42 WG-2-y h2 CHANGES_REQUESTED 0 "[$(_rv_rev CHANGES_REQUESTED 2020-01-02T00:00:00Z h2),$(_rv_rev APPROVED 2020-01-03T00:00:00Z h2)]")" \
    || { sp_teardown; return 1; }
  assert_eq "$(printf '%s' "$CEL96_MAIL" | grep -c 'changes requested' || true)" "0" || { sp_teardown; return 1; }
  sp_teardown
}

test_cel96_changes_requested_on_the_current_head_is_still_nagged() {
  _cel96_sweep "$(_rv_pr 41 WG-1-x h1 CHANGES_REQUESTED 0 "[$(_rv_rev APPROVED 2020-01-01T00:00:00Z h0),$(_rv_rev CHANGES_REQUESTED 2020-01-02T00:00:00Z h1)]")" \
    || { sp_teardown; return 1; }
  assert_contains "$CEL96_MAIL" "PR #41 on widget has changes requested" || { sp_teardown; return 1; }
  sp_teardown
  # an approval submitted later, but of an OLD head, answers nothing
  _cel96_sweep "$(_rv_pr 42 WG-2-y h2 CHANGES_REQUESTED 0 "[$(_rv_rev CHANGES_REQUESTED 2020-01-02T00:00:00Z h2),$(_rv_rev APPROVED 2020-01-03T00:00:00Z h1)]")" \
    || { sp_teardown; return 1; }
  assert_contains "$CEL96_MAIL" "PR #42 on widget has changes requested" || { sp_teardown; return 1; }
  sp_teardown
}

# --- a PR waiting on the owner is not nudged -----------------------------------
# A PR linked to an open `cel decide` question (`--pr <repo>#<n>`) is blocked
# on the owner, so NO steward nudge about it - approved, changes, red, no
# ticket - goes out until the decision closes. An unlinked PR in the same repo
# is nudged as ever. gadget lists the same PRs, and no decision links it.
#   7 red, 9 approved, 11 changes requested, 12 no ticket: linked
#   8 red, 10 approved: unlinked
_decision_pr_box() {
  _rv_box || return 1
  _rv_list someone/widget "$(_rv_pr 7 WG-1-x h7 "" 1)" "$(_rv_pr 9 WG-3-z h9 APPROVED 0)" \
    "$(_rv_pr 11 WG-4-c h11 CHANGES_REQUESTED 0)" "$(_rv_pr 12 noticket h12 "" 0)" \
    "$(_rv_pr 10 WG-5-a h10 APPROVED 0)" "$(_rv_pr 8 WG-2-y h8 "" 1)"
  cp "$SP_FX/gh/someone__widget.json" "$SP_FX/gh/someone__gadget.json"
  _decision_card alpha d1 '[{"ref":"widget#7"},{"ref":"widget#9"},{"ref":"widget#11"},{"ref":"widget#12"}]' > "$(cmd_inbox path --workspace alpha)"
}

test_no_steward_nudge_of_any_kind_for_a_pr_linked_to_an_open_decision() {
  _decision_pr_box || { sp_teardown; return 1; }
  _rv >/dev/null 2>&1
  local mail n; mail="$(_rv_mail)"
  for n in 7 9 11 12; do
    assert_eq "$(printf '%s\n' "$mail" | grep -c "PR #$n " || true)" "0" || { echo "PR #$n was nudged under an open decision"; sp_teardown; return 1; }
  done
  # unlinked PRs in the same repo are still findings
  assert_contains "$mail" "PR #8 on widget has FAILING checks" || { sp_teardown; return 1; }
  assert_contains "$mail" "PR #10 on widget is APPROVED" || { sp_teardown; return 1; }
  # and the held ones spent no dedup window: nothing recorded against them
  assert_eq "$(_rv_state | grep -cE '^someone/widget#(7|9|11|12)-' || true)" "0" || { sp_teardown; return 1; }
  assert_eq "$(_rv_state | grep -cE '^someone/gadget#(7|9|11|12)-')" "7" || { _rv_state; sp_teardown; return 1; }
  sp_teardown
}

test_pr_nudges_resume_once_the_linked_decision_is_withdrawn_or_answered() {
  local how mail
  for how in withdrawn answered; do
    _decision_pr_box || { sp_teardown; return 1; }
    printf '%s\n' "{\"id\":\"r1\",\"ts\":\"2020-01-02T00:00:00+00:00\",\"kind\":\"resolution\",\"ref\":\"d1\",\"by\":\"bundle-orch\",\"to\":\"owner\",\"message\":\"$how\"}" \
      >> "$(cmd_inbox path --workspace alpha)"
    _rv >/dev/null 2>&1
    mail="$(_rv_mail)"
    assert_contains "$mail" "PR #7 on widget has FAILING checks" || { sp_teardown; return 1; }
    assert_contains "$mail" "PR #9 on widget is APPROVED" || { sp_teardown; return 1; }
    assert_contains "$mail" "PR #11 on widget has changes requested" || { sp_teardown; return 1; }
    assert_contains "$mail" "PR #12 on widget (noticket) has no" || { sp_teardown; return 1; }
    sp_teardown
  done
}

# Only the explicit --pr link counts: free text naming a PR never holds it.
# The link may come from ANY workspace's open decision, in every form --pr
# accepts, matched on the repo's identity (owner/name, case-insensitive): a
# declared name resolves through ITS workspace's url, so another workspace's
# bare `widget#7` - a repo it does not declare - names nothing here.
test_a_decision_holds_a_pr_by_repo_identity_from_any_workspace() {
  _decision_pr_box || { sp_teardown; return 1; }
  printf '%s\n' '{"id":"d1","ts":"2020-01-01T00:00:00+00:00","to":"owner","from":"bundle-orch","asker":"bundle-orch","kind":"decision","title":"widget: see gadget#7","options":[],"context":"widget #7 of the other board","blocks":"widget#7"}' \
    > "$(cmd_inbox path --workspace alpha)"
  mkdir -p "$SP_FX/beta"
  printf '  beta: {path: "%s/beta"}\n' "$SP_FX" >> "$CEL_REGISTRY"
  printf 'name: beta\nrepos:\n  - {name: wdg, url: "https://github.com/Someone/Widget.git"}\n' > "$SP_FX/beta/workspace.yaml"
  _decision_card beta d2 '[{"ref":"widget#8"},{"ref":"someone/widget#7"},{"ref":"wdg#9"}]' > "$(cmd_inbox path --workspace beta)"
  # a workspace the registry does not list yet still holds a mailbox of record
  _decision_card gamma d3 '[{"ref":"git@github.com:SOMEONE/widget.git#11"},{"ref":"https://github.com/someone/widget#12"},{"ref":"someone/gadget#10"}]' \
    > "$(cmd_inbox path --workspace gamma)"
  _rv >/dev/null 2>&1
  local mail n; mail="$(_rv_mail)"
  for n in 7 9 11 12; do
    assert_eq "$(printf '%s\n' "$mail" | grep -c "PR #$n " || true)" "0" || { echo "PR #$n was not held"; sp_teardown; return 1; }
  done
  # beta's bare widget#8 is not this widget; gadget#10 is another repo
  assert_contains "$mail" "PR #8 on widget has FAILING checks" || { sp_teardown; return 1; }
  assert_contains "$mail" "PR #10 on widget is APPROVED" || { sp_teardown; return 1; }
  sp_teardown
}

# A card the owner put off (cel decide defer) still holds its PR: it is his, only later.
test_a_deferred_decision_still_holds_its_pr() {
  _decision_pr_box || { sp_teardown; return 1; }
  { _decision_card alpha d1 '[{"ref":"widget#7"}]'
    jq -nc '{id: "d1-defer", ts: "2020-01-01T00:01:00+00:00", kind: "defer", ref: "d1", by: "owner", to: "owner", via: "cli",
      message: "deferred by owner: tomorrow", until_kind: "time", until: "2999-01-01T00:00:00Z", until_epoch: 32472144000, back: "tomorrow"}'
  } > "$(cmd_inbox path --workspace alpha)"
  _rv >/dev/null 2>&1
  local mail; mail="$(_rv_mail)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c "PR #7 " || true)" "0" || { echo "a deferred card's PR was nudged: $mail"; sp_teardown; return 1; }
  assert_contains "$mail" "PR #8 on widget has FAILING checks" || { sp_teardown; return 1; }
  sp_teardown
}

# --- a repo a lane owns ----------------------------------------------------------
# slots belongs to lane ui: while the lane runs, every one of its PR nudges
# goes to the lane; the other repos' stay the product agent's.
test_review_sweep_sends_a_lane_owned_repos_pr_nudges_to_the_lane() {
  _rv_box || { sp_teardown; return 1; }
  _rv_lane_up
  _rv_list someone/slots "$(_rv_pr 7 WGT-1-a h7 APPROVED 0)" "$(_rv_pr 8 WGT-2-b h8 CHANGES_REQUESTED 0)" \
    "$(_rv_pr 9 WGT-3-c h9 "" 1)" "$(_rv_pr 10 no-ticket h10 "" 0)"
  _rv_list someone/widget "$(_rv_pr 4 WG-1-d h4 "" 1)"
  _rv >/dev/null 2>&1
  local lane orch
  lane="$(_rv_sent | grep '^bundle-ui ' || true)"; orch="$(_rv_sent | grep '^bundle-orch ' || true)"
  assert_contains "$lane" "PR #7 on slots is APPROVED" || { _rv_sent; sp_teardown; return 1; }
  assert_contains "$lane" "PR #8 on slots has changes requested" || { sp_teardown; return 1; }
  assert_contains "$lane" "PR #9 on slots has FAILING checks" || { sp_teardown; return 1; }
  assert_contains "$lane" "PR #10 on slots (no-ticket) has no WGT ticket" || { sp_teardown; return 1; }
  # other repos are unchanged: the product agent's
  assert_contains "$orch" "PR #4 on widget has FAILING checks" || { sp_teardown; return 1; }
  case "$orch" in *slots*) echo "a lane-owned PR went to the product agent: $orch"; sp_teardown; return 1 ;; esac
  case "$lane" in *widget*) echo "another repo's PR went to the lane: $lane"; sp_teardown; return 1 ;; esac
  case "$(_rv_sent)" in *"not running"*) echo "a live lane was called down"; sp_teardown; return 1 ;; esac
  sp_teardown
}

# The lane is not running: its nudges go to the product agent, and the first
# one for each head says why - never silence, never the note twice for a head.
test_review_sweep_falls_back_to_the_product_agent_with_a_note_once_per_head() {
  _rv_box || { sp_teardown; return 1; }
  _rv_list someone/slots "$(_rv_pr 9 WGT-3-c h9 "" 1)"
  _rv >/dev/null 2>&1
  assert_eq "$(_rv_sent | grep -c .)" 1 || { _rv_sent; sp_teardown; return 1; }
  assert_contains "$(_rv_sent)" "bundle-orch steward: PR #9 on slots has FAILING checks" || { _rv_sent; sp_teardown; return 1; }
  assert_contains "$(_rv_sent)" "bundle-ui" || { sp_teardown; return 1; }
  assert_contains "$(_rv_sent)" "not running" || { sp_teardown; return 1; }
  assert_contains "$(_rv_sent)" "cel agent start solo --product bundle --lane ui" || { sp_teardown; return 1; }
  # the nudge's window passes (still the same head): the nudge again, no note
  sed -i '/#9-red /d' "$CEL_STEWARD_STATE"
  _rv >/dev/null 2>&1
  assert_eq "$(_rv_sent | grep -c .)" 2 || { sp_teardown; return 1; }
  assert_contains "$(_rv_sent | sed -n 2p)" "bundle-orch steward: PR #9 on slots has FAILING checks" || { sp_teardown; return 1; }
  case "$(_rv_sent | sed -n 2p)" in *"not running"*) echo "the note was said twice for one head"; sp_teardown; return 1 ;; esac
  # a push: a new head, the note once more
  _rv_list someone/slots "$(_rv_pr 9 WGT-3-c h9b "" 1)"
  sed -i '/#9-red /d' "$CEL_STEWARD_STATE"
  _rv >/dev/null 2>&1
  assert_contains "$(_rv_sent | sed -n 3p)" "not running" || { _rv_sent; sp_teardown; return 1; }
  assert_eq "$(_rv_sent | grep -c '^bundle-ui ' || true)" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# A lane is running only as itself in its own directory: the right name in
# a deleted directory is not it.
test_a_lane_in_a_deleted_directory_is_not_running() {
  _rv_box || { sp_teardown; return 1; }
  _rv_list someone/slots "$(_rv_pr 9 WGT-3-c h9 "" 1)"
  _rv_roster "{\"name\":\"bundle-ui\",\"agent_status\":\"idle\",\"pane_id\":\"w:p3\",\"cwd\":\"$SP_FX/alpha/.cel/solo/bundle/lane-ui (deleted)\"}"
  _rv >/dev/null 2>&1
  assert_contains "$(_rv_sent)" "bundle-orch " || { _rv_sent; sp_teardown; return 1; }
  sp_teardown
}

# A lane-down note is said once per head - but only once it has been SAID: a
# send that fails leaves it owed, so the next nudge for that head carries it.
test_a_failed_send_does_not_spend_the_lane_down_note() {
  _rv_box || { sp_teardown; return 1; }
  _rv_list someone/slots "$(_rv_pr 9 WGT-3-c h9 "" 1)"
  printf 'cmd_inbox() { return 1; }\n' > "$SP_STUBS"
  _rv >/dev/null 2>&1
  if grep -q '^lane-down-' "$CEL_STEWARD_STATE" 2>/dev/null; then echo "the note was marked sent by a failed send"; sp_teardown; return 1; fi
  : > "$SP_STUBS"
  sed -i '/#9-red /d' "$CEL_STEWARD_STATE"
  _rv >/dev/null 2>&1
  assert_contains "$(_rv_sent)" "not running" || { _rv_sent; sp_teardown; return 1; }
  assert_contains "$(_rv_state)" "lane-down-" || { sp_teardown; return 1; }
  sp_teardown
}

# --- parity ----------------------------------------------------------------------
# The same box through the bash `_steward_review_sweep` and the native step:
# what each said, mailed and recorded is the same, case by case.
#   widget (bundle-orch, Linear, WG|OLDWG):
#     7  approved at its head, green          -> approved
#     8  APPROVED, but of an older head       -> nothing
#     9  CHANGES_REQUESTED of an older head   -> nothing
#     10 changes at the head, then approved at the head -> nothing
#     11 changes at the head, a later approval of an older head -> changes
#     12 red (a StatusContext ERROR beside a green run), no review -> red
#     13 changes requested at the current head -> changes
#     14 draft: unticketed, approved and red  -> nothing
#     15 `Hold`, 16 `superseded`              -> nothing
#     17 unticketed, a month old              -> no ticket
#     18 ticketed by an alias, lower-case     -> nothing
#     19 unticketed but young                 -> nothing
#     20 approved at its head, held by an open decision -> nothing
#     21 approved at its head and red         -> approved only
#     22 `WG-only`: the prefix without a number -> no ticket
#     23 a colleague's (author ana), approved and red -> nothing: not ours
#   gadget: its listing fails                 -> a warning, nothing else
#   slots (lane ui, down): red                -> bundle-orch, with the note
#   beta (no ticket system): gizmo #5 unticketed and red -> red only
# #937 (b281 fourth part) named no test for its line that keeps a pass with an unreadable ticket setting from leaving a
# stamp: such a repo is not steady, so it is worked through again on the next pass (b292 names it).
test_b292_an_unreadable_ticket_setting_leaves_no_stamp_and_the_next_pass_works_the_repo() {
  _rv_box || { sp_teardown; return 1; }
  _rv_list someone/widget
  local ws="$SP_FX/alpha/workspace.yaml" good
  good="$(cat "$ws")"
  sed -i 's/^tickets: .*/tickets: [oops]/' "$ws"
  _rv >/dev/null 2>&1
  if grep -q '^review-stamp-alpha-widget ' "$CEL_STEWARD_STATE" 2>/dev/null; then
    echo "a pass whose ticket setting could not be read left a stamp" >&2
    sp_teardown; return 1
  fi
  printf '%s\n' "$good" > "$ws"
  _rv >/dev/null 2>&1
  grep -q '^review-stamp-alpha-widget ' "$CEL_STEWARD_STATE" || {
    echo "the next pass did not work the repo through and stamp it" >&2
    sp_teardown; return 1
  }
  sp_teardown
}

test_review_sweep_rust_matches_the_bash() {
  _rv_box || { sp_teardown; return 1; }
  local cr="CHANGES_REQUESTED" ap=APPROVED d1=2020-01-02T00:00:00Z d2=2020-01-03T00:00:00Z
  _rv_list someone/widget "$(_rv_pr 7 WG-1-a h7 $ap 0)" \
    "$(_rv_pr 8 WG-2-b h8 $ap 0 "[$(_rv_rev $ap $d1 h8old)]")" \
    "$(_rv_pr 9 WG-3-c h9 $cr 0 "[$(_rv_rev $cr $d1 h9old)]")" \
    "$(_rv_pr 10 WG-4-d h10 $cr 0 "[$(_rv_rev $ap $d2 h10),$(_rv_rev $cr $d1 h10)]")" \
    "$(_rv_pr 11 WG-5-e h11 $cr 0 "[$(_rv_rev $cr $d1 h11),$(_rv_rev $ap $d2 h11old)]")" \
    "$(_rv_pr 12 WG-6-f h12 "" 0 | jq -c '.statusCheckRollup += [{__typename: "StatusContext", state: "ERROR"}]')" \
    "$(_rv_pr 13 WG-7-g h13 $cr 0)" \
    "$(_rv_pr 14 exp/draft h14 $ap 1 '' '[]' true)" \
    "$(_rv_pr 15 WG-8-h h15 $ap 0 '' '[{"name":"Hold"}]')" \
    "$(_rv_pr 16 WG-9-i h16 "" 1 '' '[{"name":"bug"},{"name":"SUPERSEDED"}]')" \
    "$(_rv_pr 17 noticket h17 "" 0)" \
    "$(_rv_pr 18 oldwg-4-x h18 "" 0)" \
    "$(RV_CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)" _rv_pr 19 young-branch h19 "" 0)" \
    "$(_rv_pr 20 WG-10-j h20 $ap 0)" \
    "$(_rv_pr 21 WG-11-k h21 $ap 1)" \
    "$(_rv_pr 22 WG-only h22 "" 0)" \
    "$(RV_AUTHOR=ana _rv_pr 23 colleague-work h23 $ap 1)"
  : > "$SP_FX/gh/someone__gadget.fail"
  _rv_list someone/slots "$(_rv_pr 4 WGT-1-a h4 "" 1)"
  _decision_card alpha d1 '[{"ref":"widget#20"}]' > "$(cmd_inbox path --workspace alpha)"
  mkdir -p "$SP_FX/beta/repos/gizmo"
  printf 'name: beta\nrepos:\n  - {name: gizmo, url: "git@github.com:other/gizmo.git", prefix: GZ}\n' > "$SP_FX/beta/workspace.yaml"
  printf '  beta: {path: "%s/beta"}\n' "$SP_FX" >> "$CEL_REGISTRY"
  _rv_list other/gizmo "$(_rv_pr 5 untracked h5 "" 1)"
  # first: every branch above
  sp_save; sp_case first review_sweep
  # again: inside every window, nothing is said twice
  sp_restore; _rv >/dev/null 2>&1
  sp_save; sp_case again review_sweep
  # laneup: the lane runs (and its nudge's window has passed), so its repo's
  # nudge is its own
  sp_restore; _rv_lane_up; sed -i '/#4-red /d' "$CEL_STEWARD_STATE"
  sp_save; sp_case laneup review_sweep
  # noroster: herdr did not answer, so nothing is concluded
  sp_restore; rm -f "$T/roster.json"
  sp_save; sp_case noroster review_sweep
  local c
  for c in first again laneup noroster; do sp_same "$c" || { sp_teardown; return 1; }; done
  local mail; mail="$(sp_got first mail)"
  assert_contains "$mail" "steward: PR #7 on widget is APPROVED - action it now (merge per policy, or surface for the human)." || { sp_teardown; return 1; }
  assert_contains "$mail" "steward: PR #11 on widget has changes requested at its current head - address them on WG-5-e, push, and ask its reviewer to re-review (cel agent start reviewer --repo widget --pr 11 if none is running)." || { sp_teardown; return 1; }
  assert_contains "$mail" "PR #13 on widget has changes requested at its current head" || { sp_teardown; return 1; }
  assert_contains "$mail" "steward: PR #12 on widget has FAILING checks on WG-6-f - a red gate is a finding: fix it on the branch and push." || { sp_teardown; return 1; }
  assert_contains "$mail" "steward: PR #17 on widget (noticket) has no WG ticket in its branch name, so Linear cannot link it and it is invisible on the board. Find or create the ticket (cel-linear search / create), comment the PR link on it, and set its state. Name future branches WG-<n>-<slug>." || { sp_teardown; return 1; }
  assert_contains "$mail" "PR #22 on widget (WG-only) has no WG ticket" || { sp_teardown; return 1; }
  assert_contains "$mail" "PR #21 on widget is APPROVED" || { sp_teardown; return 1; }
  local n; for n in 8 9 10 14 15 16 18 19 20 23; do
    assert_eq "$(printf '%s\n' "$mail" | grep -c "PR #$n on" || true)" "0" || { echo "PR #$n was nudged"; sp_teardown; return 1; }
  done
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'PR #21 on widget has FAILING' || true)" "0" || { sp_teardown; return 1; }
  assert_contains "$(printf '%s\n' "$mail" | grep 'PR #4 on slots')" '"to":"bundle-orch"' || { sp_teardown; return 1; }
  assert_contains "$(printf '%s\n' "$mail" | grep 'PR #4 on slots')" "and bundle-ui is not running" || { sp_teardown; return 1; }
  assert_contains "$mail" "PR #5 on gizmo has FAILING checks on untracked" || { sp_teardown; return 1; }
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'PR #5 on gizmo (' || true)" "0" || { sp_teardown; return 1; }
  assert_contains "$(sp_got first err)" "could not list gadget's open PRs" || { sp_teardown; return 1; }
  assert_contains "$(sp_got first out)" "mailed bundle-orch: steward: PR #7 on widget is APPROVED" || { sp_teardown; return 1; }
  assert_eq "$(sp_got again mail)" "$mail" || { echo "a nudge was sent twice inside its window"; sp_teardown; return 1; }
  assert_eq "$(sp_got again out | grep -c mailed || true)" "0" || { sp_teardown; return 1; }
  assert_contains "$(sp_got laneup mail | grep 'PR #4 on slots')" '"to":"bundle-ui"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got noroster out)" "agent discovery unavailable" || { sp_teardown; return 1; }
  assert_eq "$(sp_got noroster mail)" "$mail" || { echo "mail went out on an unread roster"; sp_teardown; return 1; }
  # and the new side read every readable repo from ONE query (both
  # workspaces use the active account): only gadget, which the forge
  # refuses, was listed per repo
  sp_restore; _rv_roster '{"name":"bundle-orch","agent_status":"idle","pane_id":"w:p2","cwd":"/elsewhere"}'
  : > "$T/gh.log"; _rv >/dev/null 2>&1
  assert_eq "$(grep -c '^api graphql' "$T/gh.log")" 1 || { cat "$T/gh.log"; sp_teardown; return 1; }
  assert_eq "$(grep '^pr list' "$T/gh.log" | grep -v -c -- '--repo someone/gadget' || true)" 0 || { cat "$T/gh.log"; sp_teardown; return 1; }
  sp_teardown
}
