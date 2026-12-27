# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/decide.sh"   # cmd_inbox and cmd_decide: what agents file, what the steward left
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# THE MAIL SWEEP (rust/crates/cel-steward/src/steps/mail_sweep.rs), run as
# `cel steward --step mail_sweep` against a fixture box: workspace alpha
# (products/bundle declared, repos/lone implicit) and beta. herdr answers the
# roster in $SP_ROSTER and records every argv: the sweep mails, it never types
# into a pane.
_mail_box() {
  sp_setup || return 1
  local ws
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  for ws in alpha beta; do
    mkdir -p "$SP_FX/$ws"
    printf 'name: %s\n' "$ws" > "$SP_FX/$ws/workspace.yaml"
    printf '  %s: {path: "%s/%s"}\n' "$ws" "$SP_FX" "$ws" >> "$CEL_REGISTRY"
  done
  mkdir -p "$SP_FX/alpha/products/bundle" "$SP_FX/alpha/repos/lone"
  : > "$T/herdr.argv"
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/herdr.argv"
case "\$1 \$2" in
  "agent list") if [ -f "\$SP_ROSTER" ]; then cat "\$SP_ROSTER"; else echo '{"result":{"agents":[]}}'; fi ;;
  "workspace list") echo '{"result":{"workspaces":[]}}' ;;
  *) echo '{}' ;;
esac
SH
  chmod +x "$T/bin/herdr"
  F="$CEL_INBOX_DIR/alpha.jsonl"
}
_mail() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step mail_sweep; }
_roster() { # <agent json objects...>
  local IFS=,
  printf '{"result":{"agents":[%s]}}\n' "$*" > "$SP_ROSTER"
}
# <secs> ago, as the plane writes a ts
_ago() { date -u -d "@$(( EPOCHSECONDS - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
_item() { # <id> <ts> <from> <to> <kind> <message> [extra json]
  local x="${7:-}"; [ -n "$x" ] || x='{}'
  jq -nc --arg id "$1" --arg ts "$2" --arg from "$3" --arg to "$4" --arg kind "$5" --arg m "$6" --argjson x "$x" \
    '{id: $id, ts: $ts, from: $from, to: $to, kind: $kind, message: $m} + $x'
}
_steward_mail_to() { # <who> - the steward's mail to <who> in alpha, one JSON line each
  jq -c --arg w "$1" 'select(.from == "steward" and .to == $w)' "$F"
}
_count() { grep -c . || true; }

test_mail_reminds_the_orchestrator_and_root_by_mail_naming_the_reader() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w bundle-orch decision "merge or wait?" > "$F"
  _item 2 2020-01-01T00:00:00Z w root escalation stuck >> "$F"
  _roster '{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}' '{"name":"core","pane_id":"w:p1","cwd":"/y"}'
  _mail >/dev/null 2>&1
  assert_eq "$(grep -c '^agent prompt' "$T/herdr.argv" || true)" "0" || { sp_teardown; return 1; }
  local mail; mail="$(cmd_inbox read --for bundle-orch --workspace alpha --all 2>/dev/null)"
  assert_contains "$mail" "cel inbox read --for bundle-orch --workspace alpha" || { sp_teardown; return 1; }
  # an open decision earns no "UNRESOLVED" reminder
  assert_eq "$(printf '%s' "$mail" | grep -c 'UNRESOLVED' || true)" "0" || { sp_teardown; return 1; }
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all 2>/dev/null)" "cel inbox read --for root --workspace alpha" || { sp_teardown; return 1; }
  local n; n="$(cmd_inbox read --for bundle-orch --workspace alpha --all 2>/dev/null | wc -l)"
  _mail >/dev/null 2>&1
  assert_eq "$(cmd_inbox read --for bundle-orch --workspace alpha --all 2>/dev/null | wc -l)" "$n" || { sp_teardown; return 1; }
  sp_teardown
}

# A reminder is never itself an open item, so later reminders cannot count it
# and one blocker over many ticks leaves nothing open from the steward - and
# one live reminder, each new one superseding the last.
test_mail_one_blocker_and_many_ticks_leave_one_live_reminder() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w bundle-orch blocked "credit gone" > "$F"
  _roster '{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}'
  local i
  for i in 1 2 3 4; do CEL_STEWARD_WINDOW=0 _mail >/dev/null 2>&1; done
  assert_eq "$(cmd_inbox open --for bundle-orch --workspace alpha --json 2>/dev/null | jq -c 'select(.from == "steward")')" "" || { sp_teardown; return 1; }
  assert_eq "$(jq -c 'select(.to == "root" and (.message | test("unresolved for")))' "$F")" "" || { sp_teardown; return 1; }
  local live
  live="$(jq -rs '([.[] | select(.kind == "resolution") | .ref]) as $d
    | [.[] | select(.from == "steward" and .fp == "remind-unread") | select([.id] | inside($d) | not)] | length' "$F")"
  assert_eq "$live" "1" || { sp_teardown; return 1; }
  assert_eq "$(_steward_mail_to bundle-orch | _count)" "4" || { sp_teardown; return 1; }
  sp_teardown
}

# Worker done-reports need no action, so they never earn an unread reminder;
# nor does the steward's own mail, nor actionable mail younger than 30m.
test_mail_status_own_and_fresh_mail_raise_no_reminder() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w bundle-orch status done > "$F"
  _item 2 2020-01-01T00:00:00Z steward gadget-orch escalation "steward says" >> "$F"
  _item 3 "$(_ago 600)" w lone-orch blocked "just now" >> "$F"
  local out; out="$(CEL_STEWARD_WINDOW=0 _mail 2>&1)"
  assert_eq "$(jq -c 'select(.from == "steward" and .id != "2")' "$F")" "" || { sp_teardown; return 1; }
  assert_eq "$(printf '%s\n' "$out" | grep -c unread || true)" "0" || { echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# A mailbox that does not parse is unknown, not "nothing actionable": the
# sweep says so naming the file, wherever the torn line sits, concludes
# nothing from it - no reminder, nothing written - and goes on to the next.
test_mail_reports_a_corrupt_mailbox_as_unknown_not_empty() {
  _mail_box || { sp_teardown; return 1; }
  local torn out before decision
  decision="$(_item 1 2020-01-01T00:00:00Z w bundle-orch decision "merge or wait?")"
  _roster '{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}'
  _item 9 2020-01-01T00:00:00Z w beta-orch blocked "beta is fine" > "$CEL_INBOX_DIR/beta.jsonl"
  for torn in first last; do
    { [ "$torn" = first ] && printf '{"id":"0","ts":\n'
      printf '%s\n' "$decision"
      [ "$torn" = last ] && printf '{"id":"2","ts":\n'; } > "$F"
    before="$(cksum < "$F")"
    out="$(CEL_STEWARD_WINDOW=0 _mail 2>&1)"
    assert_contains "$out" "alpha: mailbox $F is corrupt - its unread mail is unknown" || { echo "torn line $torn"; sp_teardown; return 1; }
    assert_eq "$(cksum < "$F")" "$before" || { echo "torn line $torn: the sweep wrote to a mailbox it could not read"; sp_teardown; return 1; }
    assert_contains "$out" "beta/beta-orch: 1 unread" || { echo "torn line $torn: the next workspace was skipped"; sp_teardown; return 1; }
  done
  sp_teardown
}

# A read-only mailbox with no store beside it is a sealed one whose store is
# gone, or one that lost its permissions. The sweep says so in the refusal's own
# words, never calls it corrupt, and reminds nobody of mail it cannot vouch for.
test_mail_names_a_sealed_mailbox_whose_store_is_gone() {
  _mail_box || { sp_teardown; return 1; }
  local out
  _roster '{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}'
  _item 1 2020-01-01T00:00:00Z w bundle-orch decision "merge or wait?" > "$F"
  _item 9 2020-01-01T00:00:00Z w beta-orch blocked "beta is fine" > "$CEL_INBOX_DIR/beta.jsonl"
  chmod 444 "$F"
  out="$(CEL_STEWARD_WINDOW=0 _mail 2>&1)"
  assert_contains "$out" "$F: its owner may not write it, as after a switch to a store, but there is no" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "its mail is unknown, not empty" || { echo "$out"; sp_teardown; return 1; }
  [[ "$out" != *"is corrupt"* && "$out" != *bundle-orch* ]] || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "beta/beta-orch: 1 unread" || { echo "the next workspace was skipped"; echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# The unread rule is the inbox's (docs/mailbox-contract.md "Cursors"), from ONE
# read of the mailbox for every recipient: each one's cursor and its holes,
# mail to "all" counted for every recipient, and only
# escalations, decisions and blockers from someone other than the steward.
# No jq reads the mailbox file for it: the open decisions are lib/decide.sh's
# own read, a grep of the decision lines that jq takes on stdin, once per pass
# whatever the number of recipients.
test_mail_counts_unread_by_each_recipients_cursors_in_one_read() {
  _mail_box || { sp_teardown; return 1; }
  local realjq; realjq="$(type -P jq)"
  # one line per jq run, its arguments (a filter's newlines too) on it
  cat > "$T/bin/jq" <<SH
#!/bin/sh
{ printf '%s' "\$*" | tr '\n' ' '; echo; } >> "$T/jq.log"
exec "$realjq" "\$@"
SH
  chmod +x "$T/bin/jq"
  {
    _item 01 2020-01-03T00:00:00Z w a-orch decision m
    _item 02 2020-01-01T00:00:00Z w a-orch escalation m
    _item 03 2020-01-02T00:00:00Z steward a-orch blocked m
    _item 04 2020-01-04T00:00:00Z w a-orch status m
    _item 05 2020-01-05T00:00:00Z w all blocked m
    _item 06 2020-01-06T00:00:00Z w root decision m
    _item 07 2020-01-07T00:00:00Z w root escalation m
    printf '%s\n' '{"id":"08","kind":"resolution","ref":"06","to":"root"}'
    printf '%s\n' '{"id":"09","from":"w","to":"b-orch","kind":"blocked","message":"no ts"}'
    _item 10 2020-01-10T00:00:00Z w c-orch decision m
    printf '%s\n' '{"id":"11","from":"w","to":"d-orch","kind":"blocked","message":"no ts, nothing else"}'
  } > "$F"
  printf '02\n01' > "$CEL_INBOX_DIR/alpha.a-orch.cursor"          # read to 02, but 01 is a hole
  printf '06' > "$CEL_INBOX_DIR/alpha.root.cursor"                  # root read to 06
  printf '10' > "$CEL_INBOX_DIR/alpha.c-orch.cursor"
  printf '05' > "$CEL_INBOX_DIR/alpha.d-orch.cursor"
  : > "$T/jq.log"
  local out; out="$(CEL_STEWARD_WINDOW=0 _mail 2>&1)"
  mv "$T/jq.log" "$T/jq.sweep"
  # a-orch: 01 (a hole) and 05 (all); all: 05; b-orch: 05 and 09 (no ts:
  # the oldest is 05's); root: 07 (it read to 06)
  local w want
  for w in "a-orch:2" "all:1" "b-orch:2" "root:1"; do
    want="steward: ${w#*:} unread escalation(s)/decision(s)/blocker(s) in your celestial inbox"
    assert_contains "$(_steward_mail_to "${w%%:*}")" "$want" || { echo "recipient ${w%%:*}"; echo "$out"; sp_teardown; return 1; }
    assert_contains "$out" "alpha/${w%%:*}: ${w#*:} unread (" || { echo "$out"; sp_teardown; return 1; }
  done
  # c-orch read everything; d-orch's only mail has no age to be stale by
  assert_eq "$(_steward_mail_to c-orch)$(_steward_mail_to d-orch)" "" || { sp_teardown; return 1; }
  assert_eq "$(grep -cF "$F" "$T/jq.sweep" || true)" "0" || { cat "$T/jq.sweep"; sp_teardown; return 1; }
  assert_eq "$(grep -c -- '-cnR' "$T/jq.sweep" || true)" "2" || { cat "$T/jq.sweep"; sp_teardown; return 1; }
  # a torn line: unknown, never "nothing"
  printf '{"id":"12","ts":\n' >> "$F"
  out="$(CEL_STEWARD_WINDOW=0 _mail 2>&1)"
  assert_contains "$out" "alpha: mailbox $F is corrupt" || { sp_teardown; return 1; }
  sp_teardown
}

# The reminder goes by mail whatever the roster says; the pane only says
# whether anyone is there: root by core, an orchestrator by its
# name (or, failing that, where it stands), a worker by its own name.
test_mail_finds_each_mailbox_pane_by_its_agent_name() {
  _mail_box || { sp_teardown; return 1; }
  local who
  : > "$F"
  for who in root bundle-orch lone-orch widget-wg-1-feature gadget-orch; do
    _item "1$RANDOM" 2020-01-01T00:00:00Z w "$who" blocked m >> "$F"
  done
  _roster '{"name":"core","pane_id":"w:p1","cwd":"/y"}' '{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}' \
    '{"name":"widget-wg-1-feature","pane_id":"w:p3","cwd":"/z"}' \
    "{\"name\":\"someone\",\"pane_id\":\"w:p4\",\"cwd\":\"$SP_FX/alpha/repos/lone\"}"
  _mail >/dev/null 2>&1
  local out; out="$(_mail 2>&1)"
  for who in root bundle-orch lone-orch widget-wg-1-feature; do
    assert_contains "$out" "alpha/$who: 1 unread, oldest " || { echo "$out"; sp_teardown; return 1; }
    if printf '%s\n' "$out" | grep "alpha/$who:" | grep -q 'no pane'; then echo "$who: pane not found"; echo "$out"; sp_teardown; return 1; fi
  done
  assert_contains "$(printf '%s\n' "$out" | grep 'alpha/gadget-orch:')" "(no pane)" || { echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# --- one summary line per workspace per day, never a decision ----------------
_ask() { # <asker> <title>
  CEL_INBOX_ME="$1" cmd_decide ask --workspace alpha --title "$2" --context "The widget build broke after the alpha merge and the beta release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, beta slips." >/dev/null 2>&1
}
test_mail_summarises_owner_decisions_once_a_day() {
  _mail_box || { sp_teardown; return 1; }
  _ask bundle-orch "pick a style"
  _item 1 2020-01-01T00:00:00Z w bundle-orch blocked "credit gone" >> "$F"
  _roster '{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}'
  local i
  for i in 1 2 3; do CEL_STEWARD_WINDOW=0 _mail >/dev/null 2>&1; done
  assert_eq "$(jq -c 'select(.from == "steward" and (.message | test("owner decision")))' "$F" | _count)" "1" || { sp_teardown; return 1; }
  assert_eq "$(jq -c 'select(.from == "steward" and .kind != "status" and .kind != "resolution")' "$F")" "" || { sp_teardown; return 1; }
  assert_eq "$(jq -c 'select(.message | test("UNRESOLVED"))' "$F")" "" || { sp_teardown; return 1; }
  # nothing routed (no people:): the line reads as it always has
  assert_eq "$(jq -r 'select(.from == "steward") | .message' "$F" | grep -c 'waiting on' || true)" "0" || { sp_teardown; return 1; }
  sp_teardown
}

# The daily line says who the routed questions wait on, per person.
test_mail_summary_counts_open_decisions_per_person() {
  _mail_box || { sp_teardown; return 1; }
  local i
  for i in 1 2 3 4; do
    jq -nc --arg id "17911000000000000$i" --arg n "$i" '{id: $id, ts: "2020-01-01T00:00:00Z", to: "owner", from: "atlas-orch",
      kind: "decision", title: ("q" + $n), asker: "atlas-orch"}
      + (if $n == "1" or $n == "2" then {route: {role: "qa", product: "atlas", people: ["jo"]}}
         elif $n == "3" then {route: {role: "owner", product: null, people: ["sam", "jo"]}} else {} end)' >> "$F"
  done
  local out; out="$(CEL_STEWARD_WINDOW=0 _mail 2>&1)"
  local m; m="$(jq -r 'select(.from == "steward" and (.message | test("owner decision"))) | .message' "$F")"
  assert_contains "$m" "steward: 4 open owner decision(s) in alpha, oldest" || { sp_teardown; return 1; }
  assert_contains "$m" "waiting on jo 3, sam 1; 1 unrouted" || { sp_teardown; return 1; }
  assert_contains "$out" "alpha: 4 open owner decision(s) - see cel decide list" || { sp_teardown; return 1; }
  sp_teardown
}

# --- stale decisions get one nudge per asker per day -------------------------
test_mail_asks_each_asker_about_stale_decisions_once_a_day() {
  _mail_box || { sp_teardown; return 1; }
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"old one","asker":"bundle-orch","options":[]}' \
    '{"id":"1000000002","ts":"2020-01-02T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"old two","asker":"bundle-orch","options":[]}' \
    '{"id":"1000000003","ts":"2020-01-02T00:00:00Z","from":"gadget-orch","to":"owner","kind":"decision","title":"old three","asker":"gadget-orch","options":[]}' > "$F"
  _ask bundle-orch "fresh one"
  local i
  for i in 1 2 3; do CEL_STEWARD_WINDOW=0 _mail >/dev/null 2>&1; done
  local b; b="$(jq -c 'select(.from == "steward" and .to == "bundle-orch" and (.message | test("withdraw")))' "$F")"
  assert_eq "$(printf '%s\n' "$b" | _count)" "1" || { sp_teardown; return 1; }
  assert_contains "$b" "old one" || { sp_teardown; return 1; }
  assert_contains "$b" "old two" || { sp_teardown; return 1; }
  assert_contains "$b" "cel decide withdraw" || { sp_teardown; return 1; }
  if printf '%s' "$b" | grep -q 'fresh one'; then echo "nudged about a fresh decision"; sp_teardown; return 1; fi
  assert_eq "$(jq -c 'select(.from == "steward" and .to == "gadget-orch" and (.message | test("withdraw")))' "$F" | _count)" "1" || { sp_teardown; return 1; }
  sp_teardown
}

# A ROUTINE NOTICE asks nothing: the daily line does not count it and no
# stale ask names it. Stale asks sharing a group key are one line.
test_mail_skips_routine_notices_and_groups_stale_asks_by_key() {
  _mail_box || { sp_teardown; return 1; }
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"PR 1 wants Node 22","asker":"bundle-orch","options":[],"group_key":"node-22"}' \
    '{"id":"1000000002","ts":"2020-01-02T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"PR 2 wants Node 22","asker":"bundle-orch","options":[],"group_key":"node-22"}' \
    '{"id":"1000000003","ts":"2020-01-02T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"PR 3 landed","asker":"bundle-orch","options":[],"routine":true,"notice":"landed"}' \
    '{"id":"1000000004","ts":"2020-01-02T00:00:00Z","from":"gadget-orch","to":"owner","kind":"decision","title":"PR 4 rebased","asker":"gadget-orch","options":[],"routine":true,"notice":"rebased"}' > "$F"
  CEL_STEWARD_WINDOW=0 _mail >/dev/null 2>&1
  local m; m="$(jq -r 'select(.from == "steward" and (.message | test("owner decision\\(s\\) in alpha,"))) | .message' "$F")"
  assert_contains "$m" "steward: 2 open owner decision(s) in alpha" || { echo "$m"; sp_teardown; return 1; }
  local b; b="$(jq -r 'select(.from == "steward" and .to == "bundle-orch" and (.message | test("withdraw"))) | .message' "$F")"
  assert_contains "$b" "  [group node-22] 2 asks, oldest " || { echo "$b"; sp_teardown; return 1; }
  assert_contains "$b" "(1000000001, 1000000002)" || { echo "$b"; sp_teardown; return 1; }
  [[ "$b" != *"PR 3 landed"* && "$b" != *"PR 2 wants"* ]] || { echo "named a notice, or a grouped ask twice: $b"; sp_teardown; return 1; }
  assert_eq "$(jq -c 'select(.from == "steward" and .to == "gadget-orch")' "$F")" "" || { sp_teardown; return 1; }
  sp_teardown
}

# A re-asked question is not stale; concurrent sweeps (each its own tick
# claim, so they truly overlap) send once.
test_mail_stale_nudge_counts_from_the_last_reask_and_sends_once_concurrently() {
  _mail_box || { sp_teardown; return 1; }
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"reasked","asker":"bundle-orch","options":[]}' \
    '{"id":"1000000002","ts":"2020-01-01T00:00:00Z","from":"gadget-orch","to":"owner","kind":"decision","title":"left alone","asker":"gadget-orch","options":[]}' > "$F"
  _ask bundle-orch reasked
  local i pids=""
  for i in 1 2 3 4; do
    ( CEL_STEWARD_LOCK="$T/tick.$i.lock" _mail >/dev/null 2>&1 ) & pids="$pids $!"
  done
  # shellcheck disable=SC2086
  wait $pids
  assert_eq "$(_steward_mail_to bundle-orch)" "" || { sp_teardown; return 1; }
  assert_eq "$(_steward_mail_to gadget-orch | _count)" "1" || { sp_teardown; return 1; }
  sp_teardown
}

test_mail_fourteen_days_requires_the_asker_to_reask_or_withdraw_even_if_confirmed() {
  _mail_box || { sp_teardown; return 1; }
  local old young msg
  old="$(_ago $((15 * 86400)))"; young="$(_ago $((10 * 86400)))"
  {
    _item 1000000001 "$old" bundle-orch owner decision q '{"title":"recheck scope","asker":"bundle-orch","group_key":"release"}'
    _item 1000000002 "$young" bundle-orch owner decision q '{"title":"still recent","asker":"bundle-orch","group_key":"release"}'
    _item 1000000003 "$old" other-lead owner decision q '{"title":"another lead","asker":"other-lead"}'
  } > "$F"
  CEL_INBOX_ME=bundle-orch cmd_decide confirm 1000000001 >/dev/null 2>&1 || { sp_teardown; return 1; }
  _mail >/dev/null 2>&1
  msg="$(jq -r 'select(.from == "steward" and .to == "bundle-orch" and .fp == "decide-stale") | .message' "$F")"
  assert_contains "$msg" '14 days' || { sp_teardown; return 1; }
  assert_contains "$msg" 're-ask' || { sp_teardown; return 1; }
  assert_contains "$msg" 'cel decide withdraw' || { sp_teardown; return 1; }
  assert_contains "$msg" '[1000000001] recheck scope' || { sp_teardown; return 1; }
  assert_contains "$msg" '[1000000002] still recent' || { sp_teardown; return 1; }
  [[ "$msg" != *'another lead'* ]] || { sp_teardown; return 1; }
  sp_teardown
}

# A confirmation can still silence the three-day nudge below the fourteen-day limit.
test_mail_confirmed_decision_is_skipped_until_a_week_passes_or_it_changes() {
  _mail_box || { sp_teardown; return 1; }
  local then; then="$(_ago $((5 * 86400)))"
  {
    _item 1000000001 "$then" bundle-orch owner decision q '{"title":"confirmed","asker":"bundle-orch","options":[]}'
    _item 1000000002 "$then" bundle-orch owner decision q '{"title":"unconfirmed","asker":"bundle-orch","options":[]}'
  } > "$F"
  CEL_INBOX_ME=bundle-orch cmd_decide confirm 1000000001 --why "still blocks the release" >/dev/null 2>&1
  assert_eq "$(jq -c 'select(.kind == "confirm" and .ref == "1000000001")' "$F" | _count)" "1" || { sp_teardown; return 1; }
  # unconfirmed is listed; confirmed is not
  _mail >/dev/null 2>&1
  local m; m="$(jq -r 'select(.from == "steward" and .to == "bundle-orch") | .message' "$F")"
  assert_contains "$m" "unconfirmed" || { sp_teardown; return 1; }
  assert_contains "$m" "cel decide confirm" || { sp_teardown; return 1; }
  if printf '%s' "$m" | grep -q '\[1000000001\]'; then echo "confirmed decision re-listed"; sp_teardown; return 1; fi
  # unconfirmed still listed the next day; confirmed alone stays quiet
  : > "$CEL_STEWARD_STATE"
  _mail >/dev/null 2>&1
  assert_eq "$(_steward_mail_to bundle-orch | _count)" "2" || { sp_teardown; return 1; }
  CEL_INBOX_ME=bundle-orch cmd_decide withdraw 1000000002 --why done >/dev/null 2>&1
  : > "$CEL_STEWARD_STATE"
  _mail >/dev/null 2>&1
  assert_eq "$(_steward_mail_to bundle-orch | _count)" "2" || { sp_teardown; return 1; }
  # after the week it is listed again
  : > "$CEL_STEWARD_STATE"
  CEL_DECIDE_CONFIRM_SECS=0 _mail >/dev/null 2>&1
  assert_eq "$(_steward_mail_to bundle-orch | _count)" "3" || { sp_teardown; return 1; }
  sp_teardown
}
test_mail_a_change_after_the_confirm_relists_it_at_once() {
  _mail_box || { sp_teardown; return 1; }
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"edited","asker":"bundle-orch","options":[]}' \
    '{"id":"c1","ts":"2020-01-02T00:00:00Z","kind":"confirm","ref":"1000000001","by":"bundle-orch","to":"owner"}' \
    '{"id":"u1","ts":"2020-01-03T00:00:00Z","kind":"update","ref":"1000000001","from":"bundle-orch","to":"owner","title":"edited","context":"new"}' > "$F"
  # the confirm is days old but the edit came after it: listed now (week not over)
  CEL_DECIDE_CONFIRM_SECS=999999999 _mail >/dev/null 2>&1
  assert_eq "$(_steward_mail_to bundle-orch | _count)" "1" || { sp_teardown; return 1; }
  sp_teardown
}

# --- parity ------------------------------------------------------------------
# Ages sit 30s past a whole minute (and 30m past a whole hour), so the minutes
# and hours each side prints are the same while the two runs are seconds apart.
_mail_fixture() {
  local m=60 h=3600 i=1700000000000000
  {
    _item "${i}001" "$(_ago $((2 * h + 30)))" w bundle-orch decision "merge or wait?"
    _item "${i}002" "$(_ago $((61 * m + 30)))" w root escalation stuck
    _item "${i}003" "$(_ago $((31 * m + 30)))" w all blocked "everyone: stop"
    _item "${i}004" "$(_ago $((50 * m + 30)))" w widget-wg-1-feature blocked "need a key"
    _item "${i}005" "$(_ago $((3 * h + 30)))" w c-orch status done
    _item "${i}006" "$(_ago $((3 * h + 30)))" steward d-orch escalation "the steward's own"
    _item "${i}007" "$(_ago $((3 * h + 30)))" w "w1:p2" escalation "pane-addressed"
    _item "${i}008" "$(_ago $((45 * m + 30)))" w gadget-orch escalation "anyone there?"
    _item "${i}009" "$(_ago $((35 * m + 30)))" w lone-orch decision "which way?"
    _item "${i}010" "$(_ago $((10 * m + 30)))" w lone-orch blocked "fresh"
    # an older reminder with the key, and a legacy one without
    _item "${i}011" "$(_ago $((5 * h)))" steward bundle-orch status "steward: 1 unread escalation(s)/decision(s)/blocker(s) in your celestial inbox, old" '{"fp":"remind-unread"}'
    _item "${i}012" "$(_ago $((5 * h)))" steward root status "steward: 3 unread escalation(s) in your celestial inbox"
    _mail_decisions
  } > "$F"
  printf '%s003\n%s001' "$i" "$i" > "$CEL_INBOX_DIR/alpha.bundle-orch.cursor"   # read to 003, 001 a hole
  printf '%s002' "$i" > "$CEL_INBOX_DIR/alpha.root.cursor"                     # root read its 002
  printf '%s003' "$i" > "$CEL_INBOX_DIR/alpha.c-orch.cursor"
  printf '%s003' "$i" > "$CEL_INBOX_DIR/alpha.d-orch.cursor"
  # Root's reader is core; the frozen bash reference the parity test runs
  # (SP_BASE) still looks for it as <ws>-root, so both stand on the roster.
  _roster '{"name":"core","pane_id":"w:p1","cwd":"/y"}' '{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}' \
    '{"name":"widget-wg-1-feature","pane_id":"w:p3","cwd":"/z"}' '{"name":"alpha-root","pane_id":"w:p5","cwd":"/y"}' \
    "{\"name\":\"someone\",\"pane_id\":\"w:p4\",\"cwd\":\"$SP_FX/alpha/repos/lone\"}"
}
# owner decisions: routed and unrouted, stale and fresh, one confirmed
_mail_decisions() {
  local m=60 h=3600 d=86400 i=1700000000000000 c
  _item "${i}020" "$(_ago $((4 * d + 12 * h + 30 * m)))" atlas-orch owner decision q '{"title":"old one","asker":"atlas-orch","route":{"people":["jo"]}}'
  _item "${i}021" "$(_ago $((5 * d + 12 * h + 30 * m)))" atlas-orch owner decision q '{"title":"old two","asker":"atlas-orch","route":{"people":["sam","jo"]}}'
  _item "${i}022" "$(_ago $((2 * h + 30 * m)))" bundle-orch owner decision q '{"title":"fresh one","asker":"bundle-orch"}'
  _item "${i}023" "$(_ago $((6 * d + 30 * m)))" gadget-orch owner decision q '{"title":"confirmed one","asker":"gadget-orch"}'
  _item "${i}024" "$(_ago $((5 * d + 30 * m)))" owner owner decision q '{"title":"own note","asker":"owner"}'
  c="$(_ago $((h + 30 * m)))"
  printf '{"id":"%s025","ts":"%s","kind":"confirm","ref":"%s023","by":"gadget-orch","to":"owner"}\n' "$i" "$c" "$i"
}

# The same box through the bash `_steward_mail_sweep` and the native step:
# what each said, mailed and recorded is the same, case by case.
test_mail_sweep_rust_matches_the_bash() {
  _mail_box || { sp_teardown; return 1; }
  # first: every stale mailbox reminded (superseding the older reminders),
  # the owner summary, the stale askers asked
  _mail_fixture; sp_save; sp_case first mail_sweep
  # window: the same again inside every window - warnings only, with and
  # without a pane
  sp_restore; _mail_fixture; _mail >/dev/null 2>&1; sp_save; sp_case window mail_sweep
  # quiet: only status, the steward's own and fresh mail - nothing at all
  sp_restore; rm -f "$CEL_INBOX_DIR"/*; : > "$CEL_STEWARD_STATE"
  _item 1700000000000000005 "$(_ago 10830)" w c-orch status done > "$F"
  _item 1700000000000000006 "$(_ago 10830)" steward d-orch escalation own >> "$F"
  _item 1700000000000000010 "$(_ago 630)" w lone-orch blocked fresh >> "$F"
  sp_save; sp_case quiet mail_sweep
  # corrupt: alpha's mailbox does not parse; beta's is read all the same
  sp_restore; _mail_fixture; printf '{"id":"1","ts":\n' >> "$F"
  _item 1700000000000000099 "$(_ago 3630)" w beta-orch blocked "beta waits" > "$CEL_INBOX_DIR/beta.jsonl"
  sp_save; sp_case corrupt mail_sweep
  # unsent: the mailbox refuses writes (a migration that cannot be finished) -
  # the summary is said all the same, the stale ask says it will retry and
  # records nothing. A read-only mailbox is another case: that is a sealed one
  sp_restore; rm -f "$CEL_INBOX_DIR"/*; : > "$CEL_STEWARD_STATE"; _mail_decisions > "$F"; mkdir "$CEL_INBOX_DIR/alpha.migrate.pending"
  sp_save; sp_case unsent mail_sweep
  local c
  for c in first window quiet corrupt unsent; do sp_same "$c" || { sp_teardown; return 1; }; done
  local out mail
  out="$(sp_got first out)" mail="$(sp_got first mail)"
  for c in bundle-orch root all widget-wg-1-feature gadget-orch lone-orch; do
    assert_contains "$out" "alpha/$c: " || { echo "first: $c"; echo "$out"; sp_teardown; return 1; }
  done
  assert_contains "$out" "alpha/bundle-orch: 1 unread (120m) - mailed a reminder" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha/lone-orch: 3 unread (35m) - mailed a reminder" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha/widget-wg-1-feature: 2 unread (50m)" || { echo "$out"; sp_teardown; return 1; }
  [[ "$out" != *c-orch* && "$out" != *d-orch* && "$out" != *w1:p2* && "$out" != *alpha/owner* ]] \
    || { echo "first: reminded a mailbox with nothing actionable"; echo "$out"; sp_teardown; return 1; }
  assert_eq "$(printf '%s\n' "$mail" | grep -c '"message":"superseded by' || true)" "2" || { echo "$mail"; sp_teardown; return 1; }
  assert_contains "$mail" "steward: 5 open owner decision(s) in alpha, oldest 144h - waiting on jo 2, sam 1; 3 unrouted - 'cel decide list'" \
    || { echo "$mail"; sp_teardown; return 1; }
  assert_contains "$mail" '[<id14>] old two (5d)\n  [<id13>] old one (4d)' || { echo "$mail"; sp_teardown; return 1; }
  assert_eq "$(printf '%s\n' "$mail" | grep -c '"fp":"decide-stale"' || true)" "1" || { echo "$mail"; sp_teardown; return 1; }
  assert_contains "$(sp_got first state)" "decide-stale-alpha-atlas-orch <clock>" || { sp_teardown; return 1; }
  out="$(sp_got window out)"
  assert_contains "$out" "alpha/bundle-orch: 1 unread, oldest 120m" || { echo "$out"; sp_teardown; return 1; }
  [[ "$out" != *"bundle-orch: 1 unread, oldest 120m (no pane)"* ]] || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha/gadget-orch: 2 unread, oldest 45m (no pane)" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha/all: 1 unread, oldest 31m (no pane)" || { echo "$out"; sp_teardown; return 1; }
  # only atlas-orch, a recipient since the stale ask (mail to all counts for
  # it), is new; nothing else is said again inside its window
  assert_eq "$(printf '%s\n' "$out" | grep 'mailed a reminder')" "$(printf '%s\n' "$out" | grep 'alpha/atlas-orch: 1 unread (31m) - mailed a reminder')" \
    || { echo "$out"; sp_teardown; return 1; }
  [[ "$out" != *"owner decision"* && "$out" != *"asked "* ]] \
    || { echo "window: said again inside its window"; echo "$out"; sp_teardown; return 1; }
  assert_eq "$(sp_got quiet out)" "" || { sp_teardown; return 1; }
  out="$(sp_got corrupt out)"
  assert_contains "$out" "alpha: mailbox $CEL_INBOX_DIR/alpha.jsonl is corrupt - its unread mail is unknown" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "beta/beta-orch: 1 unread (60m) - mailed a reminder" || { echo "$out"; sp_teardown; return 1; }
  out="$(sp_got unsent out)"
  assert_contains "$out" "alpha: could not mail atlas-orch about stale decision(s); will retry next sweep" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha: 5 open owner decision(s) - see cel decide list" || { echo "$out"; sp_teardown; return 1; }
  [[ "$(sp_got unsent state)" != *decide-stale-* ]] || { echo "unsent: the day key was written"; sp_teardown; return 1; }
  sp_teardown
}

# --- b279: a mailbox that cannot be read for ten minutes is told to core ONCE, as a steward item in another
# workspace's root mailbox (core reads root's mail in every workspace, so the broken one is not needed), and
# that item is taken back when the mailbox can be read again. Nothing is written to the mailbox that cannot
# be read. The steward's first sight of the trouble is its state record, backdated here instead of waited for.
_trouble_since() { # <secs ago> - alpha has been unreadable that long
  printf 'mailbox-unreadable-since-alpha %s\n' "$(( EPOCHSECONDS - $1 ))" >> "$CEL_STEWARD_STATE"
}
_told_about_alpha() { # the steward's items about alpha's mailbox in beta's root mailbox
  jq -c 'select(.from == "steward" and .to == "root" and ((.message // "") | test("the mailbox of alpha cannot be read")))' "$CEL_INBOX_DIR/beta.jsonl" 2>/dev/null | grep -c . || true
}
test_mail_tells_core_once_through_another_workspace_after_ten_minutes_unreadable() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 700
  _mail >/dev/null 2>&1
  local bad="" n
  n="$(_told_about_alpha)"
  [ "$n" = 1 ] || bad="core is told once through beta, got $n"
  chmod 644 "$F"
  n="$(jq -c 'select(.from == "steward")' "$F" | grep -c . || true)"
  [ "$n" = 0 ] || bad="${bad:-nothing is written into the alpha mailbox by the steward: $n}"
  sp_teardown
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# gamma's trouble is first seen in this tick, seconds after the tick began: alpha's word waits for the lock of beta's
# mailbox before gamma is looked at. A first sight is never ten minutes old.
test_mail_does_not_tell_core_at_a_first_sight_later_in_a_slow_tick() {
  _mail_box || { sp_teardown; return 1; }
  _add_ws gamma
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  : >> "$CEL_INBOX_DIR/beta.jsonl"; : >> "$CEL_INBOX_DIR/gamma.jsonl"
  chmod 000 "$F" "$CEL_INBOX_DIR/gamma.jsonl"
  _trouble_since 700
  local lock n
  flock "$CEL_INBOX_DIR/beta.jsonl" sleep 4 & lock=$!
  sleep 0.3
  _mail >/dev/null 2>&1
  wait "$lock" || true
  n="$(jq -c 'select(.from == "steward" and ((.message // "") | test("the mailbox of gamma cannot be read")))' "$CEL_INBOX_DIR/beta.jsonl" 2>/dev/null | grep -c . || true)"
  chmod 644 "$F" "$CEL_INBOX_DIR/gamma.jsonl"; sp_teardown
  assert_eq "$n" 0 "core is told of gamma at its first failed look"
}

test_mail_does_not_tell_core_before_ten_minutes_unreadable() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 300
  _mail >/dev/null 2>&1
  local n; n="$(_told_about_alpha)"
  chmod 644 "$F"; sp_teardown
  assert_eq "$n" 0
}

test_mail_tells_core_about_a_trouble_once_not_on_every_tick() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 700
  _mail >/dev/null 2>&1
  _mail >/dev/null 2>&1
  _mail >/dev/null 2>&1
  local n; n="$(_told_about_alpha)"
  chmod 644 "$F"; sp_teardown
  assert_eq "$n" 1
}

test_mail_takes_back_the_word_to_core_when_the_mailbox_reads_again() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 700
  _mail >/dev/null 2>&1
  chmod 644 "$F"
  _mail >/dev/null 2>&1
  local bad="" taken
  taken="$(jq -c 'select(.from == "steward" and .to == "root" and ((.message // "") | test("^cleared: .*alpha.*can be read again")))' "$CEL_INBOX_DIR/beta.jsonl" | grep -c . || true)"
  [ "$taken" = 1 ] || bad="the word is taken back in beta once: $taken"
  grep -q '^mailbox-unreadable-since-alpha ' "$CEL_STEWARD_STATE" && bad="${bad:-the trouble is forgotten once it is right}"
  sp_teardown
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

test_mail_says_no_readable_mailbox_is_left_to_tell_core_through() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  _item 2 2020-01-01T00:00:00Z w root status "hello" > "$CEL_INBOX_DIR/beta.jsonl"
  chmod 000 "$F" "$CEL_INBOX_DIR/beta.jsonl"
  _trouble_since 700
  local out; out="$(_mail 2>&1)"
  chmod 644 "$F" "$CEL_INBOX_DIR/beta.jsonl"
  local bad=""
  case "$out" in *"no readable mailbox"*) ;; *) bad="said there is no readable mailbox to tell core through: $out" ;; esac
  [ "$(_told_about_alpha)" = 0 ] || bad="${bad:-nothing was written}"
  sp_teardown
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A trouble that ends with the mailbox NOT THERE ANY MORE takes the word back too, saying so, and forgets the
# word's record and the trouble's first sight. Red on the code that left the word open (Absent => nothing).
test_mail_takes_back_the_word_when_the_mailbox_is_not_there_any_more() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 700
  _mail >/dev/null 2>&1
  rm -f "$F"
  _mail >/dev/null 2>&1
  local bad="" taken
  taken="$(jq -c 'select(.from == "steward" and .to == "root" and .message == "cleared: the mailbox of alpha is not there any more")' "$CEL_INBOX_DIR/beta.jsonl" | grep -c . || true)"
  [ "$taken" = 1 ] || bad="the word is taken back in beta once, saying it is not there any more: $taken"
  grep -q '^mailbox-unreadable-told-alpha ' "$CEL_STEWARD_STATE" && bad="${bad:-the word's record is forgotten}"
  grep -q '^mailbox-unreadable-since-alpha ' "$CEL_STEWARD_STATE" && bad="${bad:-the trouble's first sight is forgotten}"
  sp_teardown
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A trouble that ends with the mailbox READ BUT NOT PARSING takes the word back, saying that it can be opened but
# does not parse; the corrupt mailbox keeps its own warning. Red on the code that left the word open (Corrupt => nothing).
test_mail_takes_back_the_word_when_the_mailbox_reads_but_does_not_parse() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 700
  _mail >/dev/null 2>&1
  chmod 644 "$F"
  printf '{"id":"0","ts":\n' > "$F"
  local out bad="" taken
  out="$(_mail 2>&1)"
  case "$out" in *"is corrupt"*) ;; *) bad="the corrupt mailbox keeps its own warning: $out" ;; esac
  taken="$(jq -c 'select(.from == "steward" and .to == "root" and .message == "cleared: the mailbox of alpha can be opened again, but it does not parse")' "$CEL_INBOX_DIR/beta.jsonl" | grep -c . || true)"
  [ "$taken" = 1 ] || bad="${bad:-the word is taken back in beta once, saying it does not parse: $taken}"
  grep -q '^mailbox-unreadable-told-alpha ' "$CEL_STEWARD_STATE" && bad="${bad:-the word's record is forgotten}"
  grep -q '^mailbox-unreadable-since-alpha ' "$CEL_STEWARD_STATE" && bad="${bad:-the trouble's first sight is forgotten}"
  sp_teardown
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# b279 review: the word told about alpha is in the root mailbox of the workspace it went through. Each test below
# names what it does to that workspace; the steward's own record of the word must follow it.
_told_in() { # <ws> - the steward's items about alpha's mailbox in <ws>'s root mailbox
  jq -c 'select(.from == "steward" and .to == "root" and ((.message // "") | test("the mailbox of alpha cannot be read")))' "$CEL_INBOX_DIR/$1.jsonl" 2>/dev/null | grep -c . || true
}
_add_ws() { # <ws> - registers another workspace, readable (no mailbox yet)
  mkdir -p "$SP_FX/$1"
  printf 'name: %s\n' "$1" > "$SP_FX/$1/workspace.yaml"
  printf '  %s: {path: "%s/%s"}\n' "$1" "$SP_FX" "$1" >> "$CEL_REGISTRY"
}
_drop_ws() { # <ws> - takes a workspace out of the registry
  grep -v "^  $1: " "$CEL_REGISTRY" > "$CEL_REGISTRY.tmp" && mv "$CEL_REGISTRY.tmp" "$CEL_REGISTRY"
}

# The word went through beta; beta leaves the registry. The steward tells core again, once, through gamma.
test_mail_tells_core_again_through_another_when_the_one_it_went_through_is_gone() {
  _mail_box || { sp_teardown; return 1; }
  _add_ws gamma
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 700
  _mail >/dev/null 2>&1
  _drop_ws beta
  _mail >/dev/null 2>&1
  local bad="" n
  n="$(_told_in gamma)"
  [ "$n" = 1 ] || bad="core is told again once, through gamma: $n"
  chmod 644 "$F"; sp_teardown
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# The word went through beta; alpha, the workspace it is about, leaves the registry. The word is taken back in
# beta, saying so, and both of the steward's records of alpha are dropped.
test_mail_takes_back_the_word_and_its_records_when_the_workspace_it_is_about_is_gone() {
  _mail_box || { sp_teardown; return 1; }
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 700
  _mail >/dev/null 2>&1
  _drop_ws alpha
  _mail >/dev/null 2>&1
  local bad="" taken
  taken="$(jq -c 'select(.from == "steward" and .to == "root" and .message == "cleared: the mailbox of alpha is not registered any more")' "$CEL_INBOX_DIR/beta.jsonl" | grep -c . || true)"
  [ "$taken" = 1 ] || bad="the word is taken back in beta once, saying alpha is not registered any more: $taken"
  grep -q '^mailbox-unreadable-told-alpha ' "$CEL_STEWARD_STATE" && bad="${bad:-the word's record is forgotten}"
  grep -q '^mailbox-unreadable-since-alpha ' "$CEL_STEWARD_STATE" && bad="${bad:-the trouble's first sight is forgotten}"
  sp_teardown
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# The word went through beta; beta then stays broken. Core is told once more, through gamma, and not again while gamma reads.
test_mail_tells_core_once_more_through_another_when_the_one_it_went_through_stays_broken() {
  _mail_box || { sp_teardown; return 1; }
  _add_ws gamma
  _item 1 2020-01-01T00:00:00Z w root status "hello" > "$F"
  chmod 000 "$F"
  _trouble_since 700
  _mail >/dev/null 2>&1
  chmod 000 "$CEL_INBOX_DIR/beta.jsonl"
  _mail >/dev/null 2>&1
  _mail >/dev/null 2>&1
  local bad="" n
  n="$(_told_in gamma)"
  [ "$n" = 1 ] || bad="core is told once more, through gamma, and only once: $n"
  chmod 644 "$CEL_INBOX_DIR/beta.jsonl" "$F"; sp_teardown
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}
