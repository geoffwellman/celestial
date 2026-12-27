# shellcheck shell=bash
# The dashboard reads a workspace's mail through cel (tools/dash/mail.mjs): `cel inbox export` for the records and
# `cel inbox cursors` for the read positions. A new record, a prune that rewrites the mailbox, an export that fails, a
# mailbox that has no .jsonl and a cursor's hole are each seen as the mailbox itself says, and an unchanged mailbox starts
# no `cel inbox`.
source "$CEL_ROOT/tests/lib/dash-v2-helpers.sh"

# the inbox card's record ids, sorted, one line: what the card holds (state's inbox, read through /api/state)
_mail_ids() { _v2_get "http://127.0.0.1:$DASH_PORT/api/state?ws=alpha" | jq -r '[.inbox[].id] | sort | join(",")'; }
# whether the card and the activity feed both show a message's text
_mail_shows() { _v2_get "http://127.0.0.1:$DASH_PORT/api/state?ws=alpha" | jq -e --arg t "$1" 'any(.inbox[]; .message == $t)' >/dev/null &&
  _v2_get "$(_v2_url 'activity?limit=50')" | grep -q -- "$1"; }
_mail_row() { _v2_get "http://127.0.0.1:$DASH_PORT/api/state?ws=alpha" | jq -r --arg i "$1" '.inbox[] | select(.id == $i) | .unread'; }
_mail_record() { # <id> <kind> <to> <message>: one record line, stamped a few seconds back
  printf '{"id":"%s","ts":"%s","to":"%s","from":"steward","kind":"%s","message":"%s"}\n' "$1" "$(_v2_ago 5)" "$3" "$2" "$4"
}
_mail_spawns() { grep -cE 'inbox (export|cursors)' "$CEL_SPAWN_LOG" 2>/dev/null || true; }
_mail_is() { [ "$(_mail_ids)" = "$1" ]; }
_mail_n_is() { [ "$(_mail_ids | tr ',' '\n' | wc -l | tr -d ' ')" = "$1" ]; }
_mail_row_is() { [ "$(_mail_row "$1")" = "$2" ]; }

test_mail_new_record_reaches_the_card_and_the_activity_feed() {
  _v2_boot
  _mail_ids >/dev/null || { echo "no first answer"; _v2_down; return 1; }
  _mail_record 1000000000000000005 blocked root "gizmo wedged" >> "$T/inbox/alpha.jsonl"
  _v2_wait_for 10 _mail_shows "gizmo wedged" || { echo "a new record did not reach the card and the feed"; _v2_down; return 1; }
  _v2_down
}

test_mail_a_prune_that_rewrites_the_mailbox_loses_and_doubles_nothing() {
  _v2_boot
  assert_eq "$(_mail_ids)" "1000000000000000001,1000000000000000003,1000000000000000004" || { _v2_down; return 1; }
  # a prune: the first records go, one arrives, the file is written in place
  { _mail_record 1000000000000000003 blocked root "provider down"
    _mail_record 1000000000000000004 status widget-orch "rebase please"
    _mail_record 1000000000000000005 blocked root "gizmo wedged"; } > "$T/inbox/alpha.jsonl"
  _v2_wait_for 10 _mail_is "1000000000000000003,1000000000000000004,1000000000000000005" || { echo "prune: card is $(_mail_ids)"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'activity?limit=50')" | grep -o 'provider down' | wc -l | tr -d ' ')" "1" || { _v2_down; return 1; }
  # the held line itself is rewritten: the last record the dashboard holds is replaced
  { _mail_record 1000000000000000003 blocked root "provider down"
    _mail_record 1000000000000000006 blocked root "queue stuck"; } > "$T/inbox/alpha.jsonl"
  _v2_wait_for 10 _mail_is "1000000000000000003,1000000000000000006" || { echo "rewrite of the last line: card is $(_mail_ids)"; _v2_down; return 1; }
  _v2_down
}

# A prune on a switched workspace, seen by the dashboard's own reader: mail before the prune, the prune (which
# renumbers the lines after it, as a file does), then one new line. The card shows the pruned list and the new
# line, and nothing twice.
test_mail_a_prune_on_a_switched_workspace_is_seen_once_and_the_new_line_too() {
  _v2_boot
  _mail_ids >/dev/null || { echo "no first answer"; _v2_down; return 1; }
  # a worker that is gone has a line in the mailbox: the prune archives it, and the card loses it
  CEL_INBOX_ME=t "$CEL_ROOT/bin/cel" inbox send widget-wg-9-dead "gone worker" --from steward --kind status --workspace alpha >/dev/null 2>&1 || { echo "the gone worker's line was not sent"; _v2_down; return 1; }
  _v2_wait_for 10 _mail_n_is 4 || { echo "before the switch the card is $(_mail_ids)"; _v2_down; return 1; }
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store switch alpha >/dev/null || { echo "the switch failed"; _v2_down; return 1; }
  assert_eq "$(_mail_ids | tr ',' '\n' | wc -l | tr -d ' ')" 4 || { _v2_down; return 1; }
  # the prune: only root is live. The gone worker's line is read by it first (unread mail stays 30 days now)
  CEL_INBOX_ME=widget-wg-9-dead "$CEL_ROOT/bin/cel" inbox read --workspace alpha >/dev/null 2>&1 || { echo "the gone worker did not read its line"; _v2_down; return 1; }
  local pruned
  pruned="$(_INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=root "$CEL_ROOT/bin/cel" inbox prune --workspace alpha --apply 2>&1)" || { echo "the prune failed: $pruned"; _v2_down; return 1; }
  _v2_wait_for 10 _mail_is "1000000000000000001,1000000000000000003,1000000000000000004" || { echo "after the prune ($pruned) the card is $(_mail_ids)"; _v2_down; return 1; }
  CEL_INBOX_ME=t "$CEL_ROOT/bin/cel" inbox send root "gizmo wedged" --from steward --kind blocked --workspace alpha >/dev/null 2>&1 || { echo "the new line was not sent"; _v2_down; return 1; }
  _v2_wait_for 10 _mail_shows "gizmo wedged" || { echo "the new line did not reach the card: $(_mail_ids)"; _v2_down; return 1; }
  assert_eq "$(_mail_ids | tr ',' '\n' | wc -l | tr -d ' ')" 4 || { echo "card: $(_mail_ids)"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'activity?limit=50')" | grep -o 'provider down' | wc -l | tr -d ' ')" "1" || { echo "a line was shown twice or not at all"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'activity?limit=50')" | grep -o 'gizmo wedged' | wc -l | tr -d ' ')" "1" || { echo "the new line was shown twice or not at all"; _v2_down; return 1; }
  _v2_down
}

test_mail_a_failed_export_keeps_the_last_answer_and_reads_no_mail() {
  export CEL_DASH_KEYED_TTL_MS=2000
  _v2_boot
  local before; before="$(_mail_ids)"
  assert_eq "$before" "1000000000000000001,1000000000000000003,1000000000000000004" || { _v2_down; return 1; }
  _v2_get "$(_v2_url 'activity?limit=50')" >/dev/null || { _v2_down; return 1; }
  # cel cannot read the mailbox any more; a record arrives meanwhile
  printf '#!/usr/bin/env bash\necho "inbox: alpha.jsonl is corrupt (a line is not a JSON object) - its mail is unknown, not empty" >&2\nexit 1\n' > "$T/export"
  chmod +x "$T/export"
  _mail_record 1000000000000000005 blocked root "gizmo wedged" >> "$T/inbox/alpha.jsonl"
  sleep 4
  assert_eq "$(_mail_ids)" "$before" || { echo "a failed export changed the card"; _v2_down; return 1; }
  assert_eq "$(_v2_get "$(_v2_url 'activity?limit=50')" | grep -c 'provider down')" "1" || { echo "a failed export emptied the feed"; _v2_down; return 1; }
  # cel reads again: the record shows
  rm -f "$T/export"
  _v2_wait_for 15 _mail_shows "gizmo wedged" || { echo "the record did not show once cel read again"; _v2_down; return 1; }
  _v2_down
}

test_mail_a_mailbox_cel_cannot_read_is_not_asked_for_with_every_feed() {
  _v2_boot
  _v2_get "$(_v2_url 'activity?limit=50')" >/dev/null || { _v2_down; return 1; }
  printf '#!/usr/bin/env bash\necho asked >> "%s/export.asked"\necho "inbox: alpha.jsonl is corrupt" >&2\nexit 1\n' "$T" > "$T/export"
  chmod +x "$T/export"
  _mail_record 1000000000000000005 blocked root "gizmo wedged" >> "$T/inbox/alpha.jsonl"
  # an open Activity page for 20 seconds: the feed is put together again every few of them
  local i; for i in $(seq 1 20); do _v2_get "$(_v2_url 'activity?limit=50')" >/dev/null; sleep 1; done
  local n; n="$(grep -c asked "$T/export.asked" 2>/dev/null || true)"
  assert_eq "$n" "1" || { echo "a mailbox cel cannot read was asked for $n times in 20 s"; _v2_down; return 1; }
  _v2_down
}

test_mail_landing_during_a_read_is_in_the_next_answer() {
  _v2_boot
  _mail_ids >/dev/null || { echo "no first answer"; _v2_down; return 1; }
  # an export that takes three seconds to hand over what it read at its start
  printf '#!/usr/bin/env bash\nout="$("%s/bin/cel" "$@")" || exit 1\ntouch "%s/export.read"\nsleep 3\n[ -z "$out" ] || printf "%%s\\n" "$out"\n' "$CEL_ROOT" "$T" > "$T/export"
  chmod +x "$T/export"
  _mail_record 1000000000000000005 blocked root "gizmo wedged" >> "$T/inbox/alpha.jsonl"
  _mail_ids >/dev/null &
  local first=$!
  _v2_wait_for 10 test -e "$T/export.read" || { echo "the first change started no read"; _v2_down; return 1; }
  _mail_record 1000000000000000006 blocked root "queue stuck" >> "$T/inbox/alpha.jsonl"
  local ids; ids="$(_mail_ids)"
  wait "$first"
  case "$ids" in *1000000000000000006*) ;; *) echo "mail that landed during a read is missing from the next answer: $ids"; _v2_down; return 1 ;; esac
  _v2_down
}

test_mail_an_unchanged_mailbox_starts_no_cel_inbox() {
  export CEL_SPAWN_LOG="$(mktemp)" NODE_OPTIONS="--import=$CEL_ROOT/tests/lib/spawn-count.mjs"
  _v2_boot
  _mail_ids >/dev/null && _v2_get "$(_v2_url 'activity?limit=50')" >/dev/null || { echo "no first answer"; _v2_down; return 1; }
  local before; before="$(_mail_spawns)"
  local i; for i in 1 2 3 4 5 6 7 8; do _mail_ids >/dev/null; _v2_get "$(_v2_url 'activity?limit=50')" >/dev/null; sleep 1; done
  assert_eq "$(_mail_spawns)" "$before" || { echo "an unchanged mailbox started cel inbox"; _v2_down; return 1; }
  # one new message: a bounded number of reads (one export, one cursors list), then none
  _mail_record 1000000000000000005 blocked root "gizmo wedged" >> "$T/inbox/alpha.jsonl"
  _v2_wait_for 10 _mail_shows "gizmo wedged" || { _v2_down; return 1; }
  local after; after="$(_mail_spawns)"
  [ "$(( after - before ))" -ge 1 ] && [ "$(( after - before ))" -le 2 ] || { echo "one new message started $(( after - before )) cel inbox"; _v2_down; return 1; }
  local settled; settled="$(_mail_spawns)"
  _mail_ids >/dev/null; _v2_get "$(_v2_url 'activity?limit=50')" >/dev/null; sleep 1
  assert_eq "$(_mail_spawns)" "$settled" || { _v2_down; return 1; }
  _v2_down
}

test_mail_a_mailbox_with_no_jsonl_is_read_through_cel_inbox_export() {
  _v2_boot
  rm -f "$T/inbox/alpha.jsonl"
  printf '1000000000000000007\t%s\n' "$(printf '{"id":"1000000000000000007","ts":"%s","to":"root","from":"steward","kind":"blocked","message":"served only by export"}' "$(_v2_ago 5)")" > "$T/served.tsv"
  printf '#!/usr/bin/env bash\ncat "%s"\n' "$T/served.tsv" > "$T/export"
  chmod +x "$T/export"
  _v2_wait_for 10 _mail_shows "served only by export" || { echo "the record cel export serves is not shown"; _v2_down; return 1; }
  _v2_down
}

test_mail_a_cursors_hole_makes_its_message_unread() {
  _v2_boot
  # root read up to 4, but skipped 3: a hole, which `cel inbox count` counts as unread
  printf '1000000000000000004\n1000000000000000003\n' > "$T/inbox/alpha.root.cursor"
  _v2_wait_for 10 _mail_row_is 1000000000000000003 true || { echo "a hole is not unread: $(_mail_row 1000000000000000003)"; _v2_down; return 1; }
  # read it: the hole goes, and the id is below the mark
  printf '1000000000000000004' > "$T/inbox/alpha.root.cursor"
  _v2_wait_for 10 _mail_row_is 1000000000000000003 false || { echo "a read message is still unread: $(_mail_row 1000000000000000003)"; _v2_down; return 1; }
  _v2_down
}
