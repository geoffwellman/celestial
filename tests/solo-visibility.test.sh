# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/fleet.sh"
source "$CEL_ROOT/lib/solo.sh"
source "$CEL_ROOT/tests/lib/mail-record.sh"

# A products workspace with `bundle` (widget+gadget) and `lone`; neither
# declares a mode, so both are solo.
_sv_ws() {
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/lone" "$T/.cel"
}

# --- fleet -------------------------------------------------------------------
# A solo unit says so, and counts the worktrees its agent keeps.
test_fleet_unit_carries_the_mode_and_the_solo_worktrees() {
  _sv_ws
  mkdir -p "$T/.cel/solo/bundle/feat-a" "$T/.cel/solo/bundle/feat-b" "$T/.cel/solo/bundle/scratch"
  : > "$T/.cel/solo/bundle/feat-a/.git"; : > "$T/.cel/solo/bundle/feat-b/.git"   # scratch is no worktree
  local u; u="$(_fleet_unit "$T" bundle "")"
  assert_eq "$(printf '%s' "$u" | jq -r .mode)" solo
  assert_eq "$(printf '%s' "$u" | jq -r .solo_worktrees)" 2
  u="$(_fleet_unit "$T" lone "")"
  assert_eq "$(printf '%s' "$u" | jq -r .mode)" solo
  assert_eq "$(printf '%s' "$u" | jq -r .solo_worktrees)" 0
  rm -rf "$T"
}
# A product still set to the retired fleet mode is drawn with the way out.
test_fleet_text_draws_a_solo_unit_and_a_legacy_fleet_one() {
  local doc out
  doc='{"box":{"available_mb":1,"total_mb":2},"workspaces":[{"name":"w","root":{"unread":0,"open":0},"units":[
    {"name":"bundle","mode":"solo","orch":"LIVE","orch_rss_mb":5,"repos":["a","b"],"declared":true,"solo_worktrees":3},
    {"name":"lone","mode":"fleet","orch":"-","orch_rss_mb":0,"repos":["lone"],"declared":false}]}]}'
  out="$(_fleet_render "$doc")"
  assert_contains "$(printf '%s\n' "$out" | grep bundle)" "solo LIVE  worktrees 3"
  ! printf '%s\n' "$out" | grep -q 'workers' || { echo "a row counts workers"; return 1; }
  assert_contains "$(printf '%s\n' "$out" | grep lone)" "(retired: cel mode lone solo)"
}
# Live lanes show on the solo unit, from the roster the fleet read holds.
test_fleet_shows_a_solo_products_live_lanes() {
  _sv_ws
  local roster
  roster="$(jq -nc --arg a "$T/.cel/solo/bundle/lane-ui" --arg b "$T/.cel/solo/bundle/lane-api" \
    '{result:{agents:[{name:"bundle-ui",cwd:$a,agent_status:"idle"},{name:"bundle-api",cwd:$b,agent_status:"working"}]}}')"
  assert_eq "$(_fleet_unit "$T" bundle "$roster" | jq -c .lanes)" '["api","ui"]'
  local doc='{"box":{"available_mb":1,"total_mb":2},"workspaces":[{"name":"w","root":{"unread":0,"open":0},"units":[
    {"name":"bundle","mode":"solo","orch":"LIVE","orch_rss_mb":5,"repos":["a"],"declared":true,"solo_worktrees":1,"lanes":["api","ui"]}]}]}'
  assert_contains "$(_fleet_render "$doc" | grep bundle)" "lanes: api,ui"
  rm -rf "$T"
}

# --- the ready-PR finder the steward nudges with -----------------------------
H=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
# merge: self, so land would merge at all; `suite` is the protected check and
# is green on every head unless SV_RED_CHECK names one. A PR read on its own
# (`pr view`) is the list's entry for it.
_sv_gh() { # <pr-list-json>
  printf '%s' "$1" > "$T/list.json"
  sed -i 's/merge: humans-only/merge: self/' "$T/workspace.yaml"
  cat > "$T/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "pr list") cat "$T/list.json";;
  "pr view") jq -c --argjson n "\$3" --arg red "\${SV_RED_CHECK:-none}" '.[] | select(.number == \$n)
               | if .headRefOid == \$red then .statusCheckRollup = [{name: "suite", conclusion: "FAILURE"}] else . end' "$T/list.json";;
  *) case "\$2" in
       */protection) [ -z "\${SV_NO_PROTECTION:-}" ] && echo '{"required_status_checks":{"contexts":["suite"]}}';;
       */rules/branches/*) echo '[[]]';;
       *) echo '{}';;
     esac;;
esac
EOF
  chmod +x "$T/gh"; export GH="$T/gh"
}
_pr() { # <num> <review> <rollup> [draft] [mergeable] [head]
  jq -nc --argjson n "$1" --arg r "$2" --arg c "$3" --argjson d "${4:-false}" --arg m "${5:-MERGEABLE}" --arg h "${6:-$H}" \
    '{number:$n, state:"OPEN", headRefOid:$h, baseRefName:"main", isDraft:$d, mergeable:$m, reviewDecision:$r, statusCheckRollup:[{name:"suite", conclusion:$c}]}'
}
test_solo_ready_prs_lists_only_what_land_would_merge() {
  _sv_ws
  _sv_gh "[$(_pr 1 APPROVED SUCCESS),$(_pr 2 APPROVED FAILURE),$(_pr 3 APPROVED SUCCESS true),$(_pr 4 APPROVED SUCCESS false CONFLICTING),$(_pr 5 REVIEW_REQUIRED SUCCESS),$(_pr 6 "" SUCCESS)]"
  # #6 has no GitHub approval but a recorded verdict for its exact head
  printf '{"widget#6":{"verdict":"approved","head":"%s"}}' "$H" > "$T/.cel/solo-reviews.json"
  local got; got="$(solo_ready_prs "$T" bundle | awk -F'\t' '$1=="widget"{print $2}' | sort -n | paste -sd, -)"
  assert_eq "$got" "1,6"
  rm -rf "$T"
}
test_solo_ready_prs_needs_the_verdict_for_the_current_head() {
  _sv_ws
  _sv_gh "[$(_pr 6 "" SUCCESS)]"
  printf '{"widget#6":{"verdict":"approved","head":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}' > "$T/.cel/solo-reviews.json"
  assert_eq "$(solo_ready_prs "$T" bundle)" ""
  rm -rf "$T"
}
# Never looser than land: humans-only, no readable protection, or the
# protected check not green on the head each mean land would refuse.
test_solo_ready_prs_is_never_looser_than_land() {
  _sv_ws
  _sv_gh "[$(_pr 1 APPROVED SUCCESS)]"
  sed -i 's/merge: self/merge: humans-only/' "$T/workspace.yaml"
  assert_eq "$(solo_ready_prs "$T" bundle)" ""
  sed -i 's/merge: humans-only/merge: self/' "$T/workspace.yaml"
  assert_eq "$(SV_NO_PROTECTION=1 solo_ready_prs "$T" bundle)" ""
  assert_eq "$(SV_RED_CHECK="$H" solo_ready_prs "$T" bundle)" ""
  assert_contains "$(solo_ready_prs "$T" bundle)" "widget	1	$H"
  rm -rf "$T"
}
# IN A STEWARD'S TICK THE LIST IT HOLDS SAYS THE DECISION (b263): the same PRs are
# ready as when each is asked about, and no PR is read for its reviews. What the
# held list does not say is still asked.
test_solo_ready_prs_in_a_tick_reads_no_pr_for_its_decision() {
  _sv_ws
  _sv_gh "[$(_pr 1 APPROVED SUCCESS),$(_pr 5 REVIEW_REQUIRED SUCCESS),$(_pr 6 "" SUCCESS),$(_pr 7 CHANGES_REQUESTED SUCCESS),$(_pr 8 "" SUCCESS),$(_pr 9 APPROVED SUCCESS),$(_pr 10 CHANGES_REQUESTED SUCCESS)]"
  sed -i "2i echo \"\$*\" >> \"$T/gh.log\"" "$T/gh"
  # 6 and 10 approved on record at the head; 8 for an older one; 9 asked for changes on record, approved on the forge
  jq -nc --arg h "$H" --arg o "${H//a/b}" '{"widget#6": {verdict: "approved", head: $h}, "widget#8": {verdict: "approved", head: $o},
    "widget#9": {verdict: "changes", head: $h}, "widget#10": {verdict: "approved", head: $h}}' > "$T/.cel/solo-reviews.json"
  local asked held
  asked="$(solo_ready_prs "$T" bundle | awk '$1 == "widget"')"
  assert_eq "$(cut -f2 <<<"$asked" | sort -n | paste -sd, -)" "1,6,9,10" || { rm -rf "$T"; return 1; }
  : > "$T/gh.log"
  (
    export _SOLO_OWNED_REUSE=1
    solo_owned_prs_reset
    { solo_owned_prs_load "$T" widget && solo_owned_prs_load "$T" gadget; } || exit 1
    held="$(solo_ready_prs "$T" bundle | awk '$1 == "widget"')"
    assert_eq "$held" "$asked" || exit 1
    ! grep -q 'reviewDecision,reviews$' "$T/gh.log" || { echo 'a PR was read for its reviews'; cat "$T/gh.log"; exit 1; }
    # a list that names no decision settles only the recorded approvals: the rest are asked
    _SOLO_OWNED_GH["$T|widget"]="$(jq -c 'map(del(.reviewDecision))' <<<"${_SOLO_OWNED_GH["$T|widget"]}")"
    assert_eq "$(solo_ready_prs "$T" bundle | awk '$1 == "widget"')" "$asked" || exit 1
    assert_eq "$(grep -c '^pr view .*/widget .*reviewDecision,reviews$' "$T/gh.log")" 5
  ) || { rm -rf "$T"; return 1; }
  # while the verdict file does not parse, nothing is ready: the extra reviewers' word cannot be read (solo_extra_approvals)
  printf '{"widget#6": ' > "$T/.cel/solo-reviews.json"
  assert_eq "$(solo_ready_prs "$T" bundle)" ""
  rm -rf "$T"
}
# A Forgejo repo is listed by the same rules, not skipped: its open PRs by
# this account (every page), approved at the head, every check green and the
# base's required one among them.
test_solo_ready_prs_lists_a_forgejo_pr_land_would_merge() {
  _sv_ws
  _sv_gh "[]"
  source "$CEL_ROOT/tests/lib/forgejo-stub.sh"; _forgejo_stub "$T"
  yq -y '(.repos[] | select(.name == "widget")) |= (.url = "git@forgejo-ct.internal:geoff/gizmo.git" | .forge = "forgejo" | .host = "http://forgejo.internal")' \
    "$T/workspace.yaml" > "$T/w" && mv "$T/w" "$T/workspace.yaml"
  export STUB_FJ_STATUSES='[{"id":61,"context":"ci / test (pull_request)","status":"success"}]'
  assert_eq "$(solo_ready_prs "$T" bundle)" "widget	31	$FJ_FIXTURE_HEAD" || { cat "$FJ_LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$FJ_LOG")" "pulls?state=open&poster=geoff" || { rm -rf "$T"; return 1; }
  assert_eq "$(STUB_FJ_STATUSES='[{"id":62,"context":"ci / test (pull_request)","status":"pending"}]' solo_ready_prs "$T" bundle)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(STUB_FJ_STATUSES='[{"id":63,"context":"ci / docs","status":"success"}]' solo_ready_prs "$T" bundle)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(STUB_FJ_PROT=denied solo_ready_prs "$T" bundle)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(STUB_FJ_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb solo_ready_prs "$T" bundle)" "" || { echo "listed an approval of an older head"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- the steward ---------------------------------------------------------------
# The product's own agent is told, once per head; the steward lands nothing.
test_steward_nudges_a_solo_agent_once_per_ready_head() {
  source "$CEL_ROOT/lib/steward.sh"
  _sv_ws
  export CEL_REGISTRY="$T/registry.yaml"; registry_add demo "$T" ""
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  solo_ready_prs() { [ "$2" = bundle ] && printf 'widget\t7\t%s\n' "${READY_HEAD:-$H}"; }
  mail_record_to "$T/mail"
  READY_HEAD="$H" _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 1
  assert_contains "$(cat "$T/mail")" "send bundle-orch"
  assert_contains "$(cat "$T/mail")" "cel pr land widget#7"
  # still once when the default four-hour window has long passed (five days)
  sed -i "s/^\(solo-ready-[^ ]*\) [0-9]*\$/\1 $(( $(date +%s) - 432000 ))/" "$T/state"
  READY_HEAD="$H" _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 1
  # a new push is a new fact
  READY_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 2
  rm -rf "$T"
}

# A ready PR linked to an open owner decision (`cel decide ask --pr`) waits on
# the owner: no "land it" while the question is open, and the nudge for that
# same head goes out once it is withdrawn. An unlinked ready PR is told as ever.
test_steward_holds_land_it_for_a_pr_linked_to_an_open_decision() {
  source "$CEL_ROOT/lib/steward.sh"
  _sv_ws
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"; registry_add demo "$T" ""
  mkdir -p "$CEL_INBOX_DIR"
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  solo_ready_prs() { [ "$2" = bundle ] && printf 'widget\t7\t%s\nwidget\t8\t%s\n' "$H" "$H"; }
  mail_record_to "$T/mail"
  printf '%s\n' '{"id":"d1","ts":"2026-11-08T00:00:00+00:00","to":"owner","from":"bundle-orch","asker":"bundle-orch","kind":"decision","title":"which plan","options":[],"context":"x","blocks":"","prs":[{"ref":"someone/widget#7"}]}' \
    > "$CEL_INBOX_DIR/demo.jsonl"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c 'widget#7' "$T/mail" || true)" 0 || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/mail")" "cel pr land widget#8" || { rm -rf "$T"; return 1; }
  printf '%s\n' '{"id":"r1","ts":"2026-11-08T01:00:00+00:00","kind":"resolution","ref":"d1","by":"bundle-orch","to":"owner","message":"withdrawn"}' \
    >> "$CEL_INBOX_DIR/demo.jsonl"
  _steward_solo_sweep >/dev/null
  assert_contains "$(cat "$T/mail")" "cel pr land widget#7"
  assert_eq "$(grep -c 'widget#8' "$T/mail")" 1   # said once, not again
  rm -rf "$T"
}
