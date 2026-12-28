# shellcheck shell=bash
# `cel inbox strays`: the mailboxes no registered workspace is named by, that still hold unread mail -
# how many unread (each message once), since when (the earliest unread), and who has not read it. It
# reads only: no cursor moves and no message text is printed. Backups and archives are not mailboxes. A
# mailbox that cannot be read is named and the status is 1; with none, the status is 0 and it says so.
source "$CEL_ROOT/tests/lib/mail-workspaces.sh"

# Five messages in a mailbox no workspace is registered under: two to root, two to bob, one to carol.
# Root has read its own, so the unread are bob's two and carol's one.
_st_fill() {
  mw_registry alpha
  mw_cel inbox send root "m1" --from steward --workspace gone --kind escalation >/dev/null 2>&1
  mw_cel inbox send root "m2" --from steward --workspace gone --kind escalation >/dev/null 2>&1
  mw_cel inbox send bob "b1" --from steward --workspace gone >/dev/null 2>&1
  mw_cel inbox send bob "b2" --from steward --workspace gone >/dev/null 2>&1
  mw_cel inbox send carol "c1" --from steward --workspace gone >/dev/null 2>&1
  mw_cel inbox read --for root --workspace gone >/dev/null 2>&1
  # a registered mailbox's mail is never a stray
  mw_cel inbox send bob "x" --from steward --workspace alpha >/dev/null 2>&1
}

test_strays_counts_unread_only_and_names_each_recipient() {
  mw_setup || return 1
  _st_fill
  mw_cel inbox strays --json >"$MW/json" 2>"$MW/err"; local rc=$?
  assert_eq "$rc" 0 || { cat "$MW/err"; return 1; }
  assert_eq "$(jq -r '.strays | length' "$MW/json")" 1 || { cat "$MW/json"; return 1; }
  assert_eq "$(jq -r '.strays[0].workspace' "$MW/json")" gone || return 1
  assert_eq "$(jq -r '.strays[0].unread' "$MW/json")" 3 || { cat "$MW/json"; return 1; }
  assert_eq "$(jq -r '[.strays[0].recipients[] | "\(.recipient)=\(.unread)"] | join(" ")' "$MW/json")" "bob=2 carol=1" || return 1
  assert_eq "$(jq -r '.strays[0].since' "$MW/json")" "$(jq -r 'select(.to == "bob") | .ts' "$MW/inbox/gone.jsonl" | head -n1)" \
    || { echo "since is not the earliest unread message's time"; return 1; }
}

# The text form names the mailbox, its count, and the command that reads it; it prints no message text.
test_strays_text_names_the_read_command_and_prints_no_message_text() {
  mw_setup || return 1
  _st_fill
  mw_cel inbox strays >"$MW/out" 2>"$MW/err"; local rc=$?
  assert_eq "$rc" 0 || { cat "$MW/err"; return 1; }
  assert_contains "$(cat "$MW/out")" "gone: 3 unread since " || { cat "$MW/out"; return 1; }
  assert_contains "$(cat "$MW/out")" "for bob (2), carol (1)" || return 1
  assert_contains "$(cat "$MW/out")" "cel inbox read --for bob --workspace gone" || return 1
  [[ "$(cat "$MW/out")" != *b1* && "$(cat "$MW/out")" != *c1* ]] || { echo "message text was printed"; return 1; }
}

# No cursor moves and the mailbox is untouched: the strays report is a look.
test_strays_moves_no_cursor() {
  mw_setup || return 1
  _st_fill
  local before after
  before="$(cat "$MW/inbox"/gone* | md5sum)"
  mw_cel inbox strays --json >/dev/null 2>&1
  mw_cel inbox strays >/dev/null 2>&1
  after="$(cat "$MW/inbox"/gone* | md5sum)"
  assert_eq "$after" "$before" || { echo "strays changed a mailbox or a cursor"; return 1; }
  mw_cel inbox count --for bob --workspace gone >"$MW/count" 2>/dev/null
  assert_eq "$(cat "$MW/count")" 2 || { echo "bob's unread changed after strays: $(cat "$MW/count")"; return 1; }
}

# Backups and archives in the folder are not mailboxes: they never appear.
test_backups_and_archives_are_not_mailboxes() {
  mw_setup || return 1
  _st_fill
  cp "$MW/inbox/gone.jsonl" "$MW/inbox/old.bak-20261205.jsonl"
  cp "$MW/inbox/gone.jsonl" "$MW/inbox/gone.archive.jsonl"
  cp "$MW/inbox/gone.jsonl" "$MW/inbox/gone.jsonl.bak-20261205"
  mw_cel inbox strays --json >"$MW/json" 2>/dev/null
  assert_eq "$(jq -r '[.strays[].workspace] | join(",")' "$MW/json")" gone || { cat "$MW/json"; return 1; }
}

# A mailbox that cannot be read is named, the status is 1, and the readable ones are still listed.
test_an_unreadable_mailbox_is_named_and_the_status_is_1() {
  mw_setup || return 1
  _st_fill
  printf 'not a message\n' >"$MW/inbox/broken.jsonl"
  local rc=0
  mw_cel inbox strays --json >"$MW/json" 2>"$MW/err" || rc=$?
  assert_eq "$rc" 1 || { echo "status $rc, want 1"; return 1; }
  assert_eq "$(jq -r '.unreadable[0].workspace' "$MW/json")" broken || { cat "$MW/json"; return 1; }
  assert_eq "$(jq -r '.strays[0].workspace' "$MW/json")" gone || return 1
  rc=0
  mw_cel inbox strays >"$MW/out" 2>"$MW/err" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$MW/err")" "broken: cannot be read" || { cat "$MW/err"; return 1; }
}

# None: the status is 0 and the answer says so (text on stderr, an empty list in JSON).
test_with_no_stray_mail_the_status_is_0_and_says_so() {
  mw_setup || return 1
  mw_registry alpha
  mw_cel inbox send bob "x" --from steward --workspace alpha >/dev/null 2>&1
  mw_cel inbox strays >"$MW/out" 2>"$MW/err"; local rc=$?
  assert_eq "$rc" 0 || { cat "$MW/err"; return 1; }
  assert_contains "$(cat "$MW/err")" "no stray mail" || return 1
  mw_cel inbox strays --json >"$MW/json" 2>/dev/null
  assert_eq "$(jq -c . "$MW/json")" '{"strays":[],"unreadable":[]}' || return 1
}
