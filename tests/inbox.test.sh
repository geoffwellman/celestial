# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/outside-suite.sh"
rt_fixture_install

# THE MAILBOX IS RUST (lib/rt.sh): every test here drives `cel inbox` through
# bin/cel, as an agent, a hook, a person or a bash library (cmd_inbox) does.
_cel_inbox() { "$CEL_ROOT/bin/cel" inbox "$@"; }
_inbox_sandbox() { CEL_INBOX_DIR="$(mktemp -d)"; export CEL_INBOX_DIR; rt_mail_switch "$CEL_INBOX_DIR" || exit 1; }
# die() is exit: run a function in a subshell so assert_fails sees a status
_inbox_sub() { ( "$@" ); }
# `cel inbox <args...>` as agent <mailbox> (CEL_ROLE solo), with its status
_inbox_as() { CEL_ROLE=solo CEL_INBOX_ME="$1" timeout 10 "$CEL_ROOT/bin/cel" inbox "${@:2}" 2>&1; echo "rc=$?"; }
# THE SWITCHED SET, run in CI: a named few of the tests above run again with every sandbox
# holding its workspaces in the store (CEL_TEST_SWITCH_WS). Each test is its own process; a failure names it.
test_a_named_set_of_mail_tests_passes_on_a_switched_workspace() {
  local t failed=0
  export CEL_TEST_SWITCH_WS="demo alpha w beta"
  for t in test_inbox_read_is_once_per_recipient test_inbox_addresses_all_and_filters_by_recipient \
           test_inbox_all_does_not_consume test_resolve_clears_it_and_only_it \
           test_open_decision_survives_being_read test_prune_dry_run_changes_nothing \
           test_prune_without_a_terminal_moves_nothing_and_says_what_it_would_take \
           test_prune_apply_moves_exactly_what_was_said \
           test_prune_keeps_unread_mail_for_a_departed_worker_for_thirty_days \
           test_prune_leaves_the_owners_cards_and_the_stewards_mail_as_they_were \
           test_prune_asks_without_the_lock_and_judges_the_yes_again \
           test_prune_keeps_what_a_recipient_that_came_alive_during_the_question_still_has \
           test_read_shows_an_update_as_one_line_not_a_second_item test_inbox_watch_is_single_per_parent_and_reader \
           test_concurrent_sends_of_one_fingerprint_open_one_item test_inbox_open_fp_lists_every_open_item_of_one_condition \
           test_inbox_append_files_records_exactly_as_given_under_the_lock \
           test_concurrent_resolves_of_one_item_close_it_once test_concurrent_bulk_resolves_close_each_item_exactly_once; do
    ( "$t" ) || { echo "$t failed on a switched workspace"; failed=1; }
  done
  return "$failed"
}

# An item is delivered ONCE per recipient: the cursor is what makes a Monitor
# and the catch-up hook safe to run against the same mailbox.
test_inbox_read_is_once_per_recipient() {
  _inbox_sandbox
  _cel_inbox send root "first" --from w1:p1 --workspace demo >/dev/null 2>&1
  _cel_inbox send root "second" --from w1:p1 --workspace demo >/dev/null 2>&1
  local out; out="$(_cel_inbox read --for root --workspace demo)"
  assert_contains "$out" "first"
  assert_contains "$out" "second"
  assert_eq "$(_cel_inbox read --for root --workspace demo)" ""
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "0"
  # a different recipient has its own cursor and has read nothing
  _cel_inbox send games-orch "yours" --workspace demo >/dev/null 2>&1
  assert_eq "$(_cel_inbox count --for games-orch --workspace demo)" "1"
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "0"
  rm -rf "$CEL_INBOX_DIR"
}

test_inbox_addresses_all_and_filters_by_recipient() {
  _inbox_sandbox
  _cel_inbox send all "broadcast" --workspace demo >/dev/null 2>&1
  _cel_inbox send someone-else "not yours" --workspace demo >/dev/null 2>&1
  local out; out="$(_cel_inbox read --for root --workspace demo)"
  assert_contains "$out" "broadcast"
  ! printf '%s' "$out" | grep -q 'not yours' || { echo "read another agent's mail"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}

# --all re-reads without disturbing the cursor: what a human runs to look.
test_inbox_all_does_not_consume() {
  _inbox_sandbox
  _cel_inbox send root "keep me" --workspace demo >/dev/null 2>&1
  assert_contains "$(_cel_inbox read --for root --workspace demo --all)" "keep me"
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "1"
  rm -rf "$CEL_INBOX_DIR"
}

test_inbox_count_is_zero_for_an_empty_mailbox() {
  _inbox_sandbox
  assert_eq "$(_cel_inbox count --for root --workspace nothing-here)" "0"
  rm -rf "$CEL_INBOX_DIR"
}

# A count is the RECIPIENT's backlog: the same number from any caller, and
# root's mail drained by root's own reader counts as read for every caller.
test_inbox_count_is_the_recipients_backlog() {
  _inbox_sandbox
  _cel_inbox send root "one" --workspace demo >/dev/null 2>&1
  _cel_inbox send root "two" --workspace demo >/dev/null 2>&1
  assert_eq "$(CEL_INBOX_ME=someone-else _cel_inbox count --for root --workspace demo)" "2"
  CEL_INBOX_ME=root _cel_inbox read --for root --workspace demo >/dev/null 2>&1
  assert_eq "$(CEL_INBOX_ME=someone-else _cel_inbox count --for root --workspace demo)" "0"
  assert_eq "$(CEL_INBOX_ME=steward _cel_inbox count --for root --workspace demo)" "0"
  rm -rf "$CEL_INBOX_DIR"
}

# No reader of demo has a place in it yet: no cursor file, and none that cel tells of.
_no_cursor_moved() { [ -z "$(find "$CEL_INBOX_DIR" -name '*.cursor')" ] && _no_places; }
_no_places() { local c; c="$(_cel_inbox cursors --workspace demo --json)" && [ -z "$c" ]; }

# AN AGENT READS ITS OWN MAIL. `read --for` someone else moves their cursor
# (their mail is gone before they see it), watch prints it, wait holds their
# one waiter's lock and count reports their backlog: an agent - its CEL_ROLE,
# or the one its launch carries - names only its own mailbox. Core's own is
# root's. A person's shell, with no agent launch above it, keeps --for.
test_inbox_for_is_an_agents_own_mailbox_only() {
  _inbox_sandbox
  _cel_inbox send root "for root only" --workspace demo >/dev/null 2>&1
  _cel_inbox send root "root's question" --kind decision --workspace demo >/dev/null 2>&1
  _cel_inbox send w1 "for w1" --workspace demo >/dev/null 2>&1
  local sub out
  for sub in read count wait watch open "resolve --all"; do
    # shellcheck disable=SC2086 # resolve --all is two words
    out="$(CEL_ROLE=solo CEL_INBOX_ME=w1 timeout 10 "$CEL_ROOT/bin/cel" inbox $sub --for root --workspace demo 2>&1; echo "rc=$?")"
    assert_contains "$out" "cel inbox ${sub% *}: mailbox root is not this agent's (w1)" || { rm -rf "$CEL_INBOX_DIR"; return 1; }
    assert_contains "$out" "rc=1" || { rm -rf "$CEL_INBOX_DIR"; return 1; }
  done
  out="$(CEL_ROLE=core timeout 10 "$CEL_ROOT/bin/cel" inbox read --for w1 --workspace demo 2>&1; echo "rc=$?")"
  assert_contains "$out" "mailbox w1 is not this agent's (root)" || { rm -rf "$CEL_INBOX_DIR"; return 1; }
  # an agent that unset CEL_ROLE still carries its launch's other marks
  out="$(CEL_ROLE_FILE=/r.md CEL_INBOX_ME=w1 "$CEL_ROOT/bin/cel" inbox read --for root --workspace demo 2>&1; echo "rc=$?")"
  assert_contains "$out" "mailbox root is not this agent's (w1)" || { rm -rf "$CEL_INBOX_DIR"; return 1; }
  # nothing of root's was read or closed: no cursor moved, no resolution
  _no_cursor_moved || { echo "a refused read moved a cursor"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  ! { rt_mail_filed demo | grep -q '"resolution"'; } || { echo "a refused resolve closed root's item"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  # its own, however it is spelled; core's root
  assert_contains "$(CEL_ROLE=solo CEL_INBOX_ME=w1 _cel_inbox read --for W1 --workspace demo 2>/dev/null)" "for w1" || { rm -rf "$CEL_INBOX_DIR"; return 1; }
  assert_eq "$(CEL_ROLE=core _cel_inbox count --for root --workspace demo 2>/dev/null)" 2 || { rm -rf "$CEL_INBOX_DIR"; return 1; }
  # the LAUNCH says who it is, --for or not: a shell (or a script) that
  # exports root's mailbox and drops its role is still the agent its launch
  # made (a fixture proc root)
  local P; P="$(mktemp -d)"
  out="$(mkdir -p "$P/$BASHPID" "$P/4242"
    printf '%s\0' CEL_ROLE=solo CEL_INBOX_ME=w1 > "$P/4242/environ"
    printf '4242 (omp) S 1 1 1' > "$P/4242/stat"
    printf '%s\0' HOME=/h > "$P/$BASHPID/environ"
    printf '%s (bash) S 4242 1 1' "$BASHPID" > "$P/$BASHPID/stat"
    CEL_PROC_DIR="$P" CEL_INBOX_ME=root "$CEL_ROOT/bin/cel" inbox read --workspace demo 2>&1; echo "rc=$?")"
  rm -rf "$P"
  assert_contains "$out" "mailbox root is not this agent's (w1)" || { rm -rf "$CEL_INBOX_DIR"; return 1; }
  # a person's own shell reads for anyone, as before
  assert_contains "$(_cel_inbox read --for root --workspace demo)" "for root only" || { rm -rf "$CEL_INBOX_DIR"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}

# WHO SIGNS (b278). An agent's mail, notices and resolutions carry the name its LAUNCH gave it, whatever the shell they are
# sent from still carries: a helper shell of a runtime can have none of it, and its mail went out as core's.
# _launched <environ of the launch>... -- <cel inbox words>: run by a child of that launch whose own environment names nobody
# (or _LAUNCHED_ME)
_launched() {
  local P rc=0; local -a launch=()
  while [ "$1" != -- ]; do launch+=("$1"); shift; done; shift
  P="$(mktemp -d)"
  ( mkdir -p "$P/$BASHPID" "$P/4242"
    if [ "${#launch[@]}" -gt 0 ]; then printf '%s\0' "${launch[@]}"; else printf 'HOME=/h\0'; fi > "$P/4242/environ"
    printf '4242 (omp) S 1 1 1' > "$P/4242/stat"
    printf 'HOME=/h\0' > "$P/$BASHPID/environ"; printf '%s (bash) S 4242 1 1' "$BASHPID" > "$P/$BASHPID/stat"
    unset CEL_INBOX_ME CEL_ROLE CEL_ROLE_FILE; export CEL_PROC_DIR="$P"; cd "$CEL_INBOX_DIR"
    [ -z "${_LAUNCHED_ME:-}" ] || export CEL_INBOX_ME="$_LAUNCHED_ME"
    "$CEL_ROOT/bin/cel" inbox "$@" 2>&1 ) || rc=$?
  rm -rf "$P"; return "$rc"
}
_signer_fixture() { _inbox_sandbox; _cel_inbox send w1 "a first item" --kind blocked --workspace demo >/dev/null 2>&1; }
_mail_from() { rt_mail_filed demo | jq -rs 'map(select(.message == $m) | .from) | join(",")' --arg m "$1"; }

test_mail_from_an_agents_bare_child_carries_the_agents_name() {
  _signer_fixture
  local id out
  out="$(_launched CEL_ROLE=solo CEL_INBOX_ME=w1 -- send bob "from a helper" --workspace demo)" || { echo "$out"; return 1; }
  assert_eq "$(_mail_from 'from a helper')" w1 || return 1
  assert_eq "$(_launched CEL_ROLE=solo CEL_INBOX_ME=w1 -- whoami)" w1 || return 1
  out="$(_launched CEL_ROLE=solo CEL_INBOX_ME=w1 -- notice landed --title "a thing landed" --workspace demo)" || { echo "$out"; return 1; }
  assert_eq "$(rt_mail_filed demo | jq -rs 'map(select(.title == "a thing landed") | .asker) | join(",")')" w1 || return 1
  id="$(rt_mail_filed demo | jq -rs 'map(select(.message == "a first item")) | .[0].id')"
  out="$(_launched CEL_ROLE=solo CEL_INBOX_ME=w1 -- resolve "$id" --workspace demo)" || { echo "$out"; return 1; }
  assert_eq "$(rt_mail_filed demo | jq -rs --arg id "$id" 'map(select(.ref == $id) | .by) | join(",")')" w1 || return 1
  # core is an agent as well, and its name is root
  out="$(_launched CEL_ROLE=core -- send bob "from core" --workspace demo)" || { echo "$out"; return 1; }
  assert_eq "$(_mail_from 'from core')" root || return 1
  rm -rf "$CEL_INBOX_DIR"
}

test_mail_an_agent_cannot_sign_is_refused_and_never_roots() {
  _signer_fixture
  local before out rc
  before="$(rt_mail_filed demo | wc -c)"
  for words in "send bob hello --workspace demo" "notice landed --title x --workspace demo" "whoami"; do
    rc=0; out="$(_launched CEL_ROLE=solo -- $words)" || rc=$?
    assert_eq "$rc" 1 || { echo "$words: $out"; return 1; }
    assert_contains "$out" "its launch names no mailbox" || return 1
  done
  # and the name its shell gives itself does not stand in for the launch's
  rc=0; out="$(_LAUNCHED_ME=owner _launched CEL_ROLE=solo -- send bob hello --workspace demo)" || rc=$?
  assert_eq "$rc" 1 || { echo "CEL_INBOX_ME=owner: $out"; return 1; }
  assert_contains "$out" "its launch names no mailbox" || return 1
  assert_eq "$(rt_mail_filed demo | wc -c)" "$before" || { echo "a refused send was written"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}

test_an_agent_signs_with_no_name_but_its_own() {
  _signer_fixture
  local before out rc name id
  id="$(rt_mail_filed demo | jq -rs '.[0].id')"; before="$(rt_mail_filed demo | wc -c)"
  for name in root owner steward w2; do
    rc=0; out="$(_launched CEL_ROLE=solo CEL_INBOX_ME=w1 -- send bob hello --from "$name" --workspace demo)" || rc=$?
    assert_eq "$rc" 1 || { echo "--from $name: $out"; return 1; }
    assert_contains "$out" "this is w1's process" || return 1
    rc=0; out="$(_launched CEL_ROLE=solo CEL_INBOX_ME=w1 -- resolve "$id" --by "$name" --workspace demo)" || rc=$?
    assert_eq "$rc" 1 || { echo "--by $name: $out"; return 1; }
  done
  rc=0; out="$(printf '{"id":"1","from":"root"}\n' | _launched CEL_ROLE=solo CEL_INBOX_ME=w1 -- append --workspace demo)" || rc=$?
  assert_eq "$rc" 1 || { echo "append: $out"; return 1; }
  assert_eq "$(rt_mail_filed demo | wc -c)" "$before" || { echo "a refused word was written"; return 1; }
  # its own name is its own to give, and a person or a service names whom it likes
  _launched CEL_ROLE=solo CEL_INBOX_ME=w1 -- send bob "own name" --from W1 --workspace demo >/dev/null || return 1
  assert_eq "$(_mail_from 'own name')" w1 || return 1
  _launched -- send bob "a service" --from steward --workspace demo >/dev/null || return 1
  assert_eq "$(_mail_from 'a service')" steward || return 1
  # Hermes passes the owner's words on from another box: a login over ssh, with no agent's launch above it
  _launched SSH_CONNECTION="192.0.2.4 50000 192.0.2.9 22" USER=owner -- \
    send bob "his words" --from owner --workspace demo >/dev/null || return 1
  assert_eq "$(_mail_from 'his words')" owner || return 1
  rm -rf "$CEL_INBOX_DIR"
}

# cel's own commands send for others whoever runs them: a decision for the person who made it, the steward for itself.
test_cels_own_commands_still_send_for_others_from_an_agents_shell() {
  _signer_fixture
  ( export CEL_ROLE=solo CEL_INBOX_ME=w1; . "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/rt.sh"
    cmd_inbox send bob "for the steward" --from steward --workspace demo >/dev/null 2>&1 ) || return 1
  assert_eq "$(_mail_from 'for the steward')" steward || return 1
  # and one that acts for somebody by name (the pipeline's cards) signs as them where no flag names anyone
  assert_eq "$( export CEL_ROLE=solo CEL_INBOX_ME=w1 CEL_SENT_BY_CEL=asker-orch; . "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/rt.sh"
    cmd_inbox whoami 2>&1 )" asker-orch || return 1
  # the mark is cmd_inbox's own: what runs after it does not have it
  ( export CEL_ROLE=solo CEL_INBOX_ME=w1; . "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/rt.sh"
    cmd_inbox count --for w1 --workspace demo >/dev/null 2>&1
    ! "$CEL_ROOT/bin/cel" inbox send bob "after it" --from steward --workspace demo >/dev/null 2>&1 ) || { echo "the mark was left behind"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}

# THE ONE EXCEPTION: a reviewer's mail COUNT is the business of the agent
# owning its pull request. Retiring a reviewer (`cel pr land`, `cel agent
# stop reviewer`, run as the product's agent) proves its mail is read, so
# `count --for <reviewer>` - a number, no cursor moved - is that agent's, by
# the reviewer's Rex receipt (its repo and PR) and the repo's product in the
# workspace the agent's launch named (CEL_WORKSPACE). Never --json (its items
# are the messages), never read, wait, watch, open or resolve, never any
# other agent's, and never by a receipt pointing at a workspace of its own.
test_inbox_count_for_a_reviewer_is_its_pull_requests_owners_alone() {
  _inbox_sandbox
  local T sub out rv=widget-pr-71-review; T="$(mktemp -d)"
  mkdir -p "$T/rex" "$T/ws" "$T/evil"
  printf 'name: demo\nproducts:\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' > "$T/ws/workspace.yaml"
  printf 'name: demo\nproducts:\n  - name: evil\n    repos: [widget]\nrepos:\n  - name: widget\n' > "$T/evil/workspace.yaml"
  jq -n --arg n "$rv" --arg ws "$T/ws" '{name:$n,role:"reviewer",repo:"widget",pr:"71",workspace:$ws}' > "$T/rex/$rv.json"
  _cel_inbox send "$rv" "re-review" --workspace demo >/dev/null 2>&1
  _cel_inbox send "$rv" "and this" --workspace demo >/dev/null 2>&1
  export CEL_REX_STATE="$T/rex" CEL_WORKSPACE="$T/ws"
  assert_eq "$(_inbox_as gadget-orch count --for "$rv" --workspace demo)" "2"$'\n'"rc=0" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  assert_eq "$(_inbox_as gadget-orch count --for "$rv" --all-workspaces --workspace demo)" "2"$'\n'"rc=0" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  # a forged receipt naming its own workspace.yaml (widget -> product evil)
  # makes no one an owner: the caller's launch workspace decides
  jq --arg ws "$T/evil" '.workspace = $ws' "$T/rex/$rv.json" > "$T/r" && mv "$T/r" "$T/rex/$rv.json"
  for out in evil-orch gadget-orch; do
    assert_contains "$(_inbox_as "$out" count --for "$rv" --workspace demo)" "mailbox $rv is not this agent's ($out)" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  done
  jq --arg ws "$T/ws" '.workspace = $ws' "$T/rex/$rv.json" > "$T/r" && mv "$T/r" "$T/rex/$rv.json"
  assert_contains "$(CEL_WORKSPACE='' _inbox_as gadget-orch count --for "$rv" --workspace demo)" "mailbox $rv is not this agent's (gadget-orch)" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  assert_eq "$(_inbox_as gadget-orch count --for "$rv" --workspace demo)" "2"$'\n'"rc=0" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  # --json carries the messages; the other verbs read, hold or close them
  for sub in "count --json" read wait watch open "resolve --all"; do
    # shellcheck disable=SC2086 # each is its argv
    out="$(_inbox_as gadget-orch $sub --for "$rv" --workspace demo)"
    assert_contains "$out" "mailbox $rv is not this agent's (gadget-orch)" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
    assert_contains "$out" "rc=1" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  done
  # nobody else's: another product's agent, the repo's name, a receipt that is no reviewer's
  for out in other-orch widget-orch; do
    assert_contains "$(_inbox_as "$out" count --for "$rv" --workspace demo)" "mailbox $rv is not this agent's ($out)" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  done
  jq '.role = "core"' "$T/rex/$rv.json" > "$T/r" && mv "$T/r" "$T/rex/$rv.json"
  assert_contains "$(_inbox_as gadget-orch count --for "$rv" --workspace demo)" "mailbox $rv is not this agent's (gadget-orch)" || { rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  # nothing was read or closed
  _no_cursor_moved || { echo "a count moved a cursor"; rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  ! { rt_mail_filed demo | grep -q '"resolution"'; } || { echo "a refused resolve closed an item"; rm -rf "$T" "$CEL_INBOX_DIR"; return 1; }
  unset CEL_REX_STATE CEL_WORKSPACE; rm -rf "$T" "$CEL_INBOX_DIR"
}

# The message body survives quoting hostile enough to break a shell append.
test_inbox_survives_quotes_and_newlines() {
  _inbox_sandbox
  _cel_inbox send root "it's \"quoted\" and has a \$dollar" --workspace demo >/dev/null 2>&1
  assert_contains "$(_cel_inbox read --for root --workspace demo)" 'it'"'"'s "quoted" and has a $dollar'
  rm -rf "$CEL_INBOX_DIR"
}

# A message read from a file still being written is an empty string. It is
# refused before anything is written, so no reader is woken for nothing.
test_inbox_send_refuses_a_blank_message_and_writes_nothing() {
  _inbox_sandbox
  local m out rc
  for m in "" "   " $'\n\t \n'; do
    rc=0; out="$(_cel_inbox send root "$m" --workspace demo 2>&1)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "a blank message was sent: '$m' ($out)"; return 1; }
    assert_contains "$out" "nothing was sent" || return 1
  done
  [ -z "$(rt_mail_filed demo)" ] || { echo "a refused message was written"; return 1; }
  _cel_inbox send root " . " --workspace demo >/dev/null 2>&1 || { echo "a message with a word in it was refused"; return 1; }
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "1" || return 1
  rm -rf "$CEL_INBOX_DIR"
}

# One already in a mailbox, from before, is still read, once and in its place.
test_inbox_a_blank_message_already_there_still_reads() {
  _inbox_sandbox
  _cel_inbox send root "before" --from ana --workspace demo >/dev/null 2>&1
  _inbox_raw demo "$(date +%s%N)" "$(date -Is)" ana status "" || return 1
  assert_eq "$(rt_mail_filed demo | sed -n 2p | jq -c '[.from, .message]')" '["ana",""]' || return 1
  _cel_inbox send root "after" --from ana --workspace demo >/dev/null 2>&1
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "3" || return 1
  local out; out="$(_cel_inbox read --for root --workspace demo)"
  assert_contains "$out" "before" || return 1
  assert_contains "$out" "after" || return 1
  assert_eq "$(grep -c 'from ana' <<< "$out")" "3" || return 1
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "0" || return 1
  rm -rf "$CEL_INBOX_DIR"
}

# ---- a mailbox that does not parse -----------------------------------------
# A torn append (a disk that filled mid-write) leaves a line jq cannot read.
# That is not "no mail": every look fails naming the file, and a read moves no
# cursor, so the mail behind the bad line is still owed once it is repaired.
_inbox_corrupt_fixture() {
  _inbox_sandbox; export CEL_INBOX_ME=root
  _cel_inbox send root "first" --workspace demo >/dev/null 2>&1
  _cel_inbox read --for root --workspace demo >/dev/null 2>&1
  _cel_inbox send root "second" --workspace demo >/dev/null 2>&1
  QID="$(_cel_inbox send root "ship it?" --kind decision --workspace demo 2>/dev/null)"
  cp "$CEL_INBOX_DIR/demo.jsonl" "$CEL_INBOX_DIR/good"
  printf '{"id":"9' >> "$CEL_INBOX_DIR/demo.jsonl"
}
test_inbox_read_of_a_corrupt_mailbox_fails_and_keeps_the_cursor() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _inbox_corrupt_fixture
  local f="$CEL_INBOX_DIR/demo.jsonl" c="$CEL_INBOX_DIR/demo.root.cursor" before out err rc=0
  before="$(cat "$c")"
  out="$(_cel_inbox read --for root --workspace demo 2>"$CEL_INBOX_DIR/err")" || rc=$?
  err="$(cat "$CEL_INBOX_DIR/err")"
  [ "$rc" -ne 0 ] || { echo "a corrupt mailbox read as a success"; return 1; }
  assert_eq "$out" ""
  assert_contains "$err" "$f is corrupt"
  ! printf '%s' "$err" | grep -q 'no unread mail' || { echo "a corrupt mailbox reported as no unread mail"; return 1; }
  assert_eq "$(cat "$c")" "$before"
  rc=0; out="$(_cel_inbox read --for root --workspace demo --json 2>/dev/null)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "--json read of a corrupt mailbox exited 0"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r '.state + " " + .file')" "corrupt $f"
  assert_eq "$(cat "$c")" "$before"
  # repaired in place, the mail behind the bad line is delivered, once
  cp "$CEL_INBOX_DIR/good" "$f"
  out="$(_cel_inbox read --for root --workspace demo 2>/dev/null)"
  assert_contains "$out" "second"
  ! printf '%s' "$out" | grep -q 'first' || { echo "re-delivered mail the cursor had passed"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}
test_inbox_unread_open_and_resolve_of_a_corrupt_mailbox_fail_naming_it() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _inbox_corrupt_fixture
  local f="$CEL_INBOX_DIR/demo.jsonl" out sum rc=0
  sum="$(cksum < "$f")"
  # the look without a cursor (the hook's `count --json`, what triage ranks)
  out="$(_cel_inbox count --json --for root --workspace demo 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "count --json exited 0 on a corrupt mailbox"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .state)" "corrupt"
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "$f is corrupt"
  rc=0; out="$(_cel_inbox open --for root --workspace demo 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "open of a corrupt mailbox exited 0"; return 1; }
  assert_eq "$out" ""
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "$f is corrupt"
  rc=0; out="$(_inbox_sub _cel_inbox resolve "$QID" --by human --workspace demo 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "resolve in a corrupt mailbox exited 0"; return 1; }
  assert_contains "$out" "$f is corrupt"
  rc=0; out="$(_inbox_sub _cel_inbox resolve --all --for root --by human --workspace demo 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "bulk resolve in a corrupt mailbox exited 0"; return 1; }
  assert_contains "$out" "$f is corrupt"
  assert_eq "$(cksum < "$f")" "$sum"
  rm -rf "$CEL_INBOX_DIR"
}
# One corrupt mailbox in a sweep neither hides the others' mail nor turns the
# sweep into a failure the hooks would drop that delivered mail for.
test_inbox_read_all_workspaces_delivers_past_a_corrupt_mailbox() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _inbox_registry_fixture
  ( CEL_INBOX_ME=t _cel_inbox send root "from beta" --workspace beta ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send root "from alpha" --workspace alpha ) >/dev/null 2>&1
  printf '{"id":"9' >> "$CEL_INBOX_DIR/alpha.jsonl"
  local out err
  out="$(CEL_INBOX_ME=monitor _cel_inbox read --for root --all-workspaces 2>"$CEL_INBOX_DIR/err")"
  err="$(cat "$CEL_INBOX_DIR/err")"
  assert_contains "$out" "[beta]"
  assert_contains "$out" "from beta"
  assert_contains "$err" "$CEL_INBOX_DIR/alpha.jsonl is corrupt"
  # with nothing else to deliver, the sweep fails rather than say "no mail"
  local rc=0
  out="$(CEL_INBOX_ME=monitor _cel_inbox read --for root --all-workspaces 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a sweep that could not read a mailbox exited 0"; return 1; }
  ! grep -q 'no unread mail' "$CEL_INBOX_DIR/err" || { echo "a corrupt sweep reported as no unread mail"; return 1; }
  # --json names the corrupt mailbox on stdout, for hooks that never see stderr
  out="$(CEL_INBOX_ME=monitor _cel_inbox read --for root --all-workspaces --json 2>/dev/null)" || true
  assert_eq "$(printf '%s' "$out" | sed 's/^\[alpha\] //' | jq -r '.state + " " + .file')" "corrupt $CEL_INBOX_DIR/alpha.jsonl"
  rm -rf "$CEL_INBOX_DIR" "$REG"
}
# The count is what the hooks ask before they read, so a corrupt mailbox must
# not count as 0 there either. stdout stays a number - the unread items before
# the first bad line, a floor - while the status is 1 and stderr names the
# file, whether the bad line is the first one or a later one.
test_inbox_count_of_a_corrupt_mailbox_fails_with_a_floor() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _inbox_sandbox; export CEL_INBOX_ME=root
  local f="$CEL_INBOX_DIR/demo.jsonl" out rc=0
  printf 'not json\n' > "$f"
  _cel_inbox send root "behind the bad line" --workspace demo >/dev/null 2>&1
  out="$(_cel_inbox count --for root --workspace demo 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "count of a mailbox torn at line 1 exited 0"; return 1; }
  assert_eq "$out" "0"
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "$f is corrupt"
  ! grep -q 'no unread mail' "$CEL_INBOX_DIR/err" || { echo "a corrupt count reported as no unread mail"; return 1; }
  : > "$f"
  _cel_inbox send root "one" --workspace demo >/dev/null 2>&1
  _cel_inbox send root "two" --workspace demo >/dev/null 2>&1
  printf '{"id":"9' >> "$f"
  _cel_inbox send root "three" --workspace demo >/dev/null 2>&1
  rc=0; out="$(_cel_inbox count --for root --workspace demo 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "count of a mailbox torn at line 3 exited 0"; return 1; }
  assert_eq "$out" "2"
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "$f is corrupt"
  rm -rf "$CEL_INBOX_DIR"
}
# A hook asks for ONE number across every mailbox: the others still count.
test_inbox_count_all_workspaces_sums_past_a_corrupt_mailbox() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _inbox_registry_fixture
  ( CEL_INBOX_ME=t _cel_inbox send root "one" --workspace alpha ) >/dev/null 2>&1
  printf 'not json\n' >> "$CEL_INBOX_DIR/alpha.jsonl"
  ( CEL_INBOX_ME=t _cel_inbox send root "two" --workspace beta ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send root "three" --workspace beta ) >/dev/null 2>&1
  local out rc=0
  out="$(CEL_INBOX_ME=monitor _cel_inbox count --for root --all-workspaces 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a sum over a corrupt mailbox exited 0"; return 1; }
  assert_eq "$out" "3"
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "$CEL_INBOX_DIR/alpha.jsonl is corrupt"
  rm -rf "$CEL_INBOX_DIR" "$REG"
}
# Every other look at a corrupt mailbox is unknown too: the facts every view
# reads (`cel inbox mail`) say corrupt rather than 0, and a condition-key
# lookup fails - while a send that carries a key still lands, as a new item,
# instead of being lost.
test_inbox_mail_and_open_fp_of_a_corrupt_mailbox_are_unknown() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _inbox_corrupt_fixture; _INBOX_ROSTER_OK=0; export _INBOX_ROSTER_OK   # no live herdr: the reader is not the question
  local f="$CEL_INBOX_DIR/demo.jsonl" out rc=0
  out="$(_cel_inbox mail --for root --workspace demo 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "mail exited 0 on a corrupt mailbox"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -c '{unread, count, open, oldest_secs, corrupt}')" \
    '{"unread":null,"count":null,"open":null,"oldest_secs":null,"corrupt":true}'
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "$f is corrupt"
  rc=0; out="$(_cel_inbox open --fp a-condition --workspace demo 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "open --fp exited 0 on a corrupt mailbox"; return 1; }
  assert_eq "$out" ""
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "$f is corrupt"
  _cel_inbox send root "still delivered" --kind blocked --fp a-condition --workspace demo >/dev/null 2>&1
  grep -q 'still delivered' "$f" || { echo "a keyed send into a corrupt mailbox was dropped"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}

# ---- decisions are a ledger, not a queue ----------------------------------
# `read` moves a cursor; a question that needs an answer must not be buried by
# the next status message. A decision or blocker stays OPEN until a resolution
# record names it, however many reads happen in between.
test_open_decision_survives_being_read() {
  _inbox_sandbox
  local id; id="$(_cel_inbox send root "ship v2 or wait?" --kind decision --from games-orch --workspace demo 2>/dev/null)"
  _cel_inbox send root "fyi build green" --from games-orch --workspace demo >/dev/null 2>&1
  _cel_inbox read --for root --workspace demo >/dev/null      # consumes both
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "0"
  local open; open="$(_cel_inbox open --for root --workspace demo)"
  assert_contains "$open" "ship v2 or wait?"
  assert_contains "$open" "$id"
  rm -rf "$CEL_INBOX_DIR"
}
test_resolve_clears_it_and_only_it() {
  _inbox_sandbox
  local a b
  a="$(_cel_inbox send root "q1" --kind decision --workspace demo 2>/dev/null)"
  b="$(_cel_inbox send root "q2" --kind blocked --workspace demo 2>/dev/null)"
  _cel_inbox resolve "$a" --by human --workspace demo >/dev/null 2>&1
  local open; open="$(_cel_inbox open --for root --workspace demo)"
  ! printf '%s' "$open" | grep -q "q1" || { echo "resolved decision still open"; return 1; }
  assert_contains "$open" "q2"
  assert_contains "$open" "$b"
  rm -rf "$CEL_INBOX_DIR"
}
test_status_mail_never_appears_in_open() {
  _inbox_sandbox
  _cel_inbox send root "just a status" --workspace demo >/dev/null 2>&1
  _cel_inbox send root "an escalation" --kind escalation --workspace demo >/dev/null 2>&1
  assert_eq "$(_cel_inbox open --for root --workspace demo)" ""
  rm -rf "$CEL_INBOX_DIR"
}
# Resolution records are bookkeeping: they must never show up as mail.
test_resolutions_are_invisible_to_read_and_count() {
  _inbox_sandbox
  local a; a="$(_cel_inbox send root "q" --kind decision --workspace demo 2>/dev/null)"
  _cel_inbox read --for root --workspace demo >/dev/null
  _cel_inbox resolve "$a" --by human --workspace demo >/dev/null 2>&1
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "0"
  assert_eq "$(_cel_inbox read --for root --workspace demo)" ""
  rm -rf "$CEL_INBOX_DIR"
}
test_resolve_refuses_an_unknown_or_non_decision_id() {
  _inbox_sandbox
  local s; s="$(_cel_inbox send root "status" --workspace demo 2>/dev/null)"
  assert_fails _inbox_sub _cel_inbox resolve "$s" --workspace demo
  assert_fails _inbox_sub _cel_inbox resolve 000 --workspace demo
  rm -rf "$CEL_INBOX_DIR"
}
# Resolving is checked against the mailbox as it stands: an item already
# closed is refused, naming who closed it, and no second record is written.
test_resolve_refuses_an_item_already_resolved() {
  _inbox_sandbox
  local a err rc=0
  a="$(_cel_inbox send root "q1" --kind decision --workspace demo 2>/dev/null)"
  _cel_inbox resolve "$a" --by human --workspace demo >/dev/null 2>&1
  err="$(_inbox_sub _cel_inbox resolve "$a" --by robot --workspace demo 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a closed item was resolved a second time"; return 1; }
  assert_contains "$err" "already resolved (by human"
  assert_eq "$(rt_mail_filed demo | jq -c --arg a "$a" 'select(.kind == "resolution" and .ref == $a)' | wc -l | tr -d ' ')" "1"
  rm -rf "$CEL_INBOX_DIR"
}
test_send_rejects_an_unknown_kind() {
  _inbox_sandbox
  assert_fails _inbox_sub _cel_inbox send root "x" --kind urgent --workspace demo
  rm -rf "$CEL_INBOX_DIR"
}

# ---- the Stop hook -----------------------------------------------------------
# Blocks ONCE when decisions are open, then lets the next stop through - a
# guard that could loop would be worse than the buried decision it prevents.
_hook_env() { # run the hook with a fake cel that reports N open decisions
  local n="$1" bin; bin="$(mktemp -d)"
  cat > "$bin/cel" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "inbox whoami") echo tester;;
  "inbox open")   for i in \$(seq 1 $n); do echo "[\$i] decision from x: q\$i"; done;;
esac
EOF
  chmod +x "$bin/cel"
  # the hook resolves cel from CEL_ROOT/bin/cel
  mkdir -p "$bin/root/bin"; cp "$bin/cel" "$bin/root/bin/cel"
  HOOK_ROOT="$bin/root"; HOOK_TMP="$(mktemp -d)"
}
test_stop_hook_blocks_once_then_passes() {
  _hook_env 2
  local err
  err="$(CEL_ROOT="$HOOK_ROOT" TMPDIR="$HOOK_TMP" bash "$CEL_ROOT/tools/hooks/inbox-guard.sh" 2>&1 >/dev/null)" && { echo "did not block with 2 open"; return 1; }
  assert_contains "$err" "2 unresolved"
  assert_contains "$err" "cel inbox open"
  CEL_ROOT="$HOOK_ROOT" TMPDIR="$HOOK_TMP" bash "$CEL_ROOT/tools/hooks/inbox-guard.sh" >/dev/null 2>&1 || { echo "blocked a second time in the same turn"; return 1; }
  rm -rf "$HOOK_ROOT" "$HOOK_TMP"
}
test_stop_hook_passes_with_nothing_open() {
  _hook_env 0
  CEL_ROOT="$HOOK_ROOT" TMPDIR="$HOOK_TMP" bash "$CEL_ROOT/tools/hooks/inbox-guard.sh" >/dev/null 2>&1 || { echo "blocked with nothing open"; return 1; }
  rm -rf "$HOOK_ROOT" "$HOOK_TMP"
}
test_stop_hook_fails_open_without_cel() {
  CEL_ROOT="$(mktemp -d)" bash "$CEL_ROOT/tools/hooks/inbox-guard.sh" >/dev/null 2>&1 || { echo "failed closed with no cel"; return 1; }
}

# A pane derives its own mailbox with the alias rule (cel_alias_norm) -
# lowercased, cut to 32 characters - so send normalises whatever string the
# sender had to hand into that same name.
test_the_recipient_is_normalised_at_send_time() {
  local T; T="$(mktemp -d)"; export CEL_INBOX_DIR="$T"; rt_mail_switch "$T" || return 1
  cel_inbox_send() { ( CEL_INBOX_ME=tester _cel_inbox send "$@" --workspace w ); }
  cel_inbox_send 'widget-WG-20-Faithful-Integrity' 'upper and long' >/dev/null
  cel_inbox_send 'widget-wg-20-faithful-integrity' 'already canonical' >/dev/null
  # both land in ONE mailbox, the one the recipient will actually look in
  local tos; tos="$(rt_mail_filed w | jq -r '.to' | sort -u)"
  assert_eq "$(printf '%s\n' "$tos" | wc -l)" "1"
  assert_eq "$tos" "$(cel_alias_norm 'widget-wg-20-faithful-integrity')"
  rm -rf "$T"
}
# ...and a recipient addressed in full still reaches a pane that answers to the
# truncated form, which is every worker with a long branch name.
test_an_overlong_recipient_reaches_the_pane_that_truncates() {
  local T; T="$(mktemp -d)"; export CEL_INBOX_DIR="$T"; rt_mail_switch "$T" || return 1
  ( CEL_INBOX_ME=tester _cel_inbox send 'product-platform-wg-46-terminal-transcript-durability' 'hi' --workspace w ) >/dev/null
  local to; to="$(rt_mail_filed w | jq -r '.to')"
  assert_eq "$to" "$(cel_alias_norm "product-platform-wg-46-terminal-transcript-durability")"
  [ "${#to}" -le 32 ] || { echo "recipient not truncated: $to"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The broadcast address is not a pane name and must survive untouched.
test_the_broadcast_address_is_left_alone() {
  local T; T="$(mktemp -d)"; export CEL_INBOX_DIR="$T"; rt_mail_switch "$T" || return 1
  ( CEL_INBOX_ME=tester _cel_inbox send all 'everyone' --workspace w ) >/dev/null
  assert_eq "$(rt_mail_filed w | jq -r '.to')" "all"
  rm -rf "$T"
}

# --- prune ------------------------------------------------------------------
_prune_fixture() { # a mailbox with mail for a live worker, a dead one, and root
  T="$(mktemp -d)"; export CEL_INBOX_DIR="$T"; rt_mail_switch "$T" || return 1
  ( CEL_INBOX_ME=t _cel_inbox send widget-wg-1-live  'to the living' --workspace w ) >/dev/null
  ( CEL_INBOX_ME=t _cel_inbox send widget-wg-2-dead  'to the departed' --workspace w ) >/dev/null
  ( CEL_INBOX_ME=t _cel_inbox send root              'to root' --workspace w ) >/dev/null
  ( CEL_INBOX_ME=t _cel_inbox send widget-orch       'to the orchestrator' --workspace w ) >/dev/null
  STUB="$T/herdr"; cat > "$STUB" <<'EOS'
#!/usr/bin/env bash
echo '{"result":{"agents":[{"name":"widget-wg-1-live"}]}}'
EOS
  chmod +x "$STUB"; export PATH="$T:$PATH"
}
# The departed worker has read its mail: the rule takes a record its recipient has read at once.
_prune_departed_reads() { CEL_INBOX_ME=widget-wg-2-dead _cel_inbox read --workspace w >/dev/null; }
# CHANGED (b296): this test read the departed worker's fresh, unread mail and expected it archived. Unread
# mail to a worker that is gone now stays for 30 days, so the fixture has that worker read its mail first.
test_prune_archives_read_mail_for_workers_that_no_longer_exist() {
  _prune_fixture
  _prune_departed_reads
  _cel_inbox prune --workspace w --apply >/dev/null
  local left; left="$(rt_mail_filed w | jq -r '.to' | sort -u | tr '\n' ' ')"
  assert_contains "$left" "widget-wg-1-live"
  assert_contains "$left" "root"
  assert_contains "$left" "widget-orch"
  ! printf '%s' "$left" | grep -q "wg-2-dead" || { echo "dead worker's mail kept"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_archived w)" "to the departed"
  rm -rf "$T"
}
# Root and the orchestrators are restarted routinely - a compaction, a model
# change, a crash - and mail sent while one was down is what it most needs on
# the way back up.
test_prune_never_touches_root_or_an_orchestrator() {
  _prune_fixture
  _cel_inbox prune --workspace w --apply >/dev/null
  assert_contains "$(rt_mail_filed w)" "to root"
  assert_contains "$(rt_mail_filed w)" "to the orchestrator"
  rm -rf "$T"
}
# herdr being unreachable is not evidence that everyone died.
test_prune_refuses_when_the_roster_is_unreadable() {
  _prune_fixture
  printf '#!/usr/bin/env bash\necho "{}"\n' > "$T/herdr"; chmod +x "$T/herdr"
  _cel_inbox prune --workspace w --apply >/dev/null 2>&1
  assert_contains "$(rt_mail_filed w)" "to the departed"
  rm -rf "$T"
}
test_prune_dry_run_changes_nothing() {
  _prune_fixture
  local before; before="$(rt_mail_filed w | wc -l)"; assert_eq "$before" 4 || return 1
  _cel_inbox prune --workspace w --dry-run >/dev/null
  assert_eq "$(rt_mail_filed w | wc -l)" "$before"
  rm -rf "$T"
}
# No terminal and no --apply: nothing moves, and the summary says what would.
test_prune_without_a_terminal_moves_nothing_and_says_what_it_would_take() {
  _prune_fixture
  _prune_departed_reads
  local before out rc=0
  before="$(rt_mail_filed w)"
  out="$(_cel_inbox prune --workspace w </dev/null 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed w)" "$before" || { echo "prune moved mail with no terminal and no --apply"; rm -rf "$T"; return 1; }
  assert_contains "$out" "would archive 1 record(s), to 1 name(s), by kind: 1 status" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "nothing moved: there is no terminal to ask on" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# --apply moves exactly the records the summary counts, and no others.
test_prune_apply_moves_exactly_what_was_said() {
  _prune_fixture
  _prune_departed_reads
  local out
  out="$(_cel_inbox prune --workspace w --apply 2>&1)" || { echo "prune --apply failed: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "archived 1 message(s)" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed w | wc -l)" 3 || { rm -rf "$T"; return 1; }
  ! rt_mail_filed w | grep -qF 'to the departed' || { echo "the departed worker's read mail was kept"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_archived w)" "to the departed" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Unread mail to a worker that is gone stays 30 days from its own time, then goes.
test_prune_keeps_unread_mail_for_a_departed_worker_for_thirty_days() {
  _prune_fixture
  local young old
  young="$(date -Is -d '29 days ago')"; old="$(date -Is -d '31 days ago')"
  { printf '{"id":"1780000000000000001","ts":"%s","to":"widget-wg-2-dead","from":"t","kind":"status","message":"29 days unread"}\n' "$young"
    printf '{"id":"1780000000000000002","ts":"%s","to":"widget-wg-2-dead","from":"t","kind":"status","message":"31 days unread"}\n' "$old"; } \
    | _cel_inbox append --workspace w || { rm -rf "$T"; return 1; }
  _cel_inbox prune --workspace w --apply >/dev/null </dev/null
  assert_contains "$(rt_mail_filed w)" "29 days unread" || { rm -rf "$T"; return 1; }
  ! rt_mail_filed w | grep -qF '31 days unread' || { echo "a 31-day unread record was kept"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_archived w)" "31 days unread" || { rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_filed w)" "to the departed" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# a1 (b296): a prune leaves the owner's cards, their answers, updates and confirmations, a to-do, a notice and the
# steward's mail where they were. Compared: cel decide list (text and JSON, age counters left out), and cel inbox
# open and read for the owner and for the steward. Red on main: the owner's records went with the dead worker's.
_a1_records() {
  local old; old="$(date -Is -d '60 days ago')"
  cat <<EOS
{"id":"1780000000000000101","ts":"$old","to":"owner","from":"w-orch","kind":"decision","title":"open card","message":"open card","fp":"decide:open card","asker":"w-orch","options":[],"context":"fixture"}
{"id":"1780000000000000102","ts":"$old","to":"owner","from":"w-orch","kind":"decision","title":"answered card","message":"answered card","fp":"decide:answered card","asker":"w-orch","options":[],"context":"fixture"}
{"id":"1780000000000000103","ts":"$old","kind":"resolution","ref":"1780000000000000102","by":"owner","to":"owner","message":"resolved by owner"}
{"id":"1780000000000000104","ts":"$old","to":"owner","from":"w-orch","kind":"decision","title":"a to-do","message":"a to-do","todo":true,"action":"do it","asker":"w-orch","options":[],"context":"fixture"}
{"id":"1780000000000000105","ts":"$old","to":"owner","from":"w-orch","kind":"decision","title":"a notice","message":"a notice","routine":true,"notice":"landed","asker":"w-orch","options":[],"context":"fixture"}
{"id":"1780000000000000106","ts":"$old","to":"owner","from":"w-orch","kind":"update","ref":"1780000000000000101","title":"open card, re-asked","message":"re-asked","options":[],"context":"fixture"}
{"id":"1780000000000000107","ts":"$old","to":"owner","from":"w-orch","kind":"confirm","ref":"1780000000000000101","message":"still needed"}
{"id":"1780000000000000108","ts":"$old","to":"steward","from":"steward","kind":"blocked","message":"steward mail"}
{"id":"1780000000000000109","ts":"$old","to":"gone-x","from":"t","kind":"status","message":"dead worker's status"}
EOS
}
_a1_views() { # what the owner and the steward see, as the decide list and the inbox read and open say it
  "$CEL_ROOT/bin/cel" decide list --json 2>/dev/null | jq -S 'walk(if type == "object" then with_entries(select(.key | endswith("_secs") | not)) else . end)'
  "$CEL_ROOT/bin/cel" decide list 2>/dev/null
  _cel_inbox open --for owner --workspace w --json
  _cel_inbox read --for owner --all --workspace w --json
  _cel_inbox open --for steward --workspace w --json
  _cel_inbox read --for steward --all --workspace w --json
}
test_prune_leaves_the_owners_cards_and_the_stewards_mail_as_they_were() {
  _inbox_sandbox
  _a1_records | _cel_inbox append --workspace w || { rm -rf "$CEL_INBOX_DIR"; return 1; }
  local before after
  before="$(_a1_views)"
  assert_contains "$("$CEL_ROOT/bin/cel" decide list --json 2>/dev/null)" "open card" || { echo "decide list does not show the card"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  assert_contains "$before" "open card" || { echo "the card is not seen: $before"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  assert_contains "$before" "steward mail" || { echo "the steward's mail is not seen"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=widget-wg-1-live _cel_inbox prune --workspace w --apply >/dev/null </dev/null
  after="$(_a1_views)"
  assert_eq "$after" "$before" || { echo "a prune changed what the owner or the steward sees"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  assert_contains "$(rt_mail_archived w)" "dead worker's status" || { echo "the dead worker's record was not archived"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}

# The agents listed are the names in $T/live: the herdr stub reads that file at each call.
_prune_live_roster() {
  printf '%s\n' "$@" > "$T/live"
  cat > "$T/herdr" <<EOS
#!/usr/bin/env bash
out=""; while read -r n; do [ -n "\$n" ] && out="\${out:+\$out,}{\"name\":\"\$n\"}"; done < "$T/live"
echo "{\"result\":{\"agents\":[\$out]}}"
EOS
  chmod +x "$T/herdr"
}
# A prune on a terminal (script) that stops at its question. Its answer goes in through fd 3, a FIFO this test
# holds open; its pid is QPID. Returns once the question is on the terminal's record.
_prune_question() {
  mkfifo "$T/answer" || return 1
  exec 3<>"$T/answer"
  script -qefc "$CEL_ROOT/bin/cel inbox prune --workspace w" "$T/typescript" < "$T/answer" >/dev/null 2>&1 & QPID=$!
  local i
  for i in $(seq 100); do grep -qa 'Move these' "$T/typescript" 2>/dev/null && return 0; sleep 0.1; done
  echo "the question was not asked: $(cat "$T/typescript" 2>/dev/null)"
  kill "$QPID" 2>/dev/null; return 1
}
# b296: the question is asked with no lock held, so mail sent while it stands is delivered at once and what a
# recipient reads meanwhile is not taken (it was not said). A yes is judged again, with the agents listed again.
test_prune_asks_without_the_lock_and_judges_the_yes_again() {
  _prune_fixture
  _prune_live_roster widget-wg-1-live
  _prune_departed_reads
  printf '{"id":"1780000000000000091","ts":"%s","to":"gone-q","from":"t","kind":"status","message":"gone-q young"}\n' "$(date -Is -d '2 days ago')" \
    | _cel_inbox append --workspace w || { rm -rf "$T"; return 1; }
  _prune_question || { rm -rf "$T"; return 1; }
  CEL_INBOX_ME=t /usr/bin/timeout 20 "$CEL_ROOT/bin/cel" inbox send root 'sent during the question' --workspace w >/dev/null 2>&1 \
    || { echo "a send waited for the question"; kill "$QPID"; exec 3>&-; rm -rf "$T"; return 1; }
  CEL_INBOX_ME=gone-q _cel_inbox read --workspace w >/dev/null
  printf 'y\n' >&3
  local rc=0; wait "$QPID" || rc=$?
  exec 3>&-
  assert_eq "$rc" 0 || { echo "prune failed: $(cat "$T/typescript")"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_archived w)" "to the departed" || { rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_filed w)" "sent during the question" || { echo "mail sent during the question was lost"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_filed w)" "gone-q young" || { echo "a record that was not said was taken"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/typescript")" "archived 1 message(s)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The departed worker comes back while the question stands: its record was said, and is kept now. Nothing moves.
test_prune_keeps_what_a_recipient_that_came_alive_during_the_question_still_has() {
  _prune_fixture
  _prune_live_roster widget-wg-1-live
  _prune_departed_reads
  _prune_question || { rm -rf "$T"; return 1; }
  _prune_live_roster widget-wg-1-live widget-wg-2-dead
  printf 'y\n' >&3
  local rc=0; wait "$QPID" || rc=$?
  exec 3>&-
  assert_eq "$rc" 0 || { echo "prune failed: $(cat "$T/typescript")"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_filed w)" "to the departed" || { echo "the returned worker's mail was taken"; rm -rf "$T"; return 1; }
  ! rt_mail_archived w | grep -qF 'to the departed' || { echo "the returned worker's mail was archived"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/typescript")" "nothing moved - none of the 1 said is still to be taken" || { cat "$T/typescript"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Discovery merges presence only: mail for a Rex reader must not be pruned
# just because that reader has no Herdr pane. The command asks lib/rex.sh
# cel_agent_list, which lists both, and honours a roster its caller already
# holds.
_inbox_rex_reader() { # <name> -> a live Rex receipt for it in $T/rex (CEL_REX_STATE); its process in REXP
  local name="$1" s
  export CEL_REX_STATE="$T/rex"; mkdir -p "$CEL_REX_STATE"
  sleep 60 & REXP=$!
  s="$(cat "/proc/$REXP/stat")"; s="${s##*) }"
  # shellcheck disable=SC2086 # the stat fields, split
  set -- $s
  jq -n --arg n "$name" --argjson pid "$REXP" --arg start "${20}" --arg d "$T" \
    '{name: $n, pid: $pid, pid_start: $start, cwd: $d, agent: "omp", agent_status: "idle", role: "solo",
      workspace: $d, backend: "rex", rex_session: "session:fixture", rex_block: "block:fixture",
      pane_id: "rex/session:fixture/block:fixture"}' > "$CEL_REX_STATE/$name.json"
}
test_inbox_discovers_both_backends_and_prune_keeps_rex_mail() {
  _prune_fixture
  _inbox_rex_reader rex-reader
  ( CEL_INBOX_ME=t _cel_inbox send rex-reader 'for Rex' --workspace w ) >/dev/null
  _prune_departed_reads
  _cel_inbox prune --workspace w --apply >/dev/null
  assert_contains "$(rt_mail_filed w)" 'for Rex' || { kill "$REXP"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_archived w)" 'to the departed' || { kill "$REXP"; rm -rf "$T"; return 1; }
  # a roster the caller holds is the answer: there the Rex reader is gone. Its mail is read first, so
  # what goes is what it has read: unread mail for a gone reader stays 30 days now.
  CEL_INBOX_ME=rex-reader _cel_inbox read --workspace w >/dev/null
  _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=widget-wg-1-live _cel_inbox prune --workspace w --apply >/dev/null
  assert_contains "$(rt_mail_archived w)" 'for Rex'
  kill "$REXP"; rm -rf "$T"
}

test_inbox_prune_keeps_every_message_when_merged_discovery_fails() {
  _prune_fixture
  # herdr answers; a Rex receipt that does not read makes the whole roster unknown
  export CEL_REX_STATE="$T/rex"; mkdir -p "$CEL_REX_STATE"
  printf '{"name":"rex-reader"}\n' > "$CEL_REX_STATE/rex-reader.json"
  _cel_inbox prune --workspace w --apply >/dev/null 2>&1
  assert_contains "$(rt_mail_filed w)" 'to the departed'
  [ -z "$(rt_mail_archived w)" ] || { echo 'pruned on failed discovery'; return 1; }
  # a caller that could not ask says so, and nothing is pruned either
  _INBOX_ROSTER_OK=0 _cel_inbox prune --workspace w --apply >/dev/null 2>&1
  [ -z "$(rt_mail_archived w)" ] || { echo 'pruned on a held "could not ask"'; return 1; }
  rm -rf "$T"
}

# In the store there is no archive file to stop prune on: prune and a send are both started while another writer has the
# store, and both go through once it lets go, in either order.
_prune_and_send_in_the_store() {
  _prune_departed_reads
  _hold_mail w || return 1
  _cel_inbox prune --workspace w --apply >/dev/null 2>&1 & local pruner=$!
  ( CEL_INBOX_ME=t _cel_inbox send widget-wg-1-live 'sent during prune' --workspace w ) >/dev/null 2>&1 & local sender=$!
  sleep 1
  kill -0 "$pruner" && kill -0 "$sender" || { echo "a writer did not wait for the store"; kill "$HELD"; return 1; }
  kill "$HELD"; wait "$HELD" 2>/dev/null || true
  wait "$pruner" || { echo "prune failed"; return 1; }
  wait "$sender" || { echo "the send failed"; return 1; }
  assert_contains "$(rt_mail_filed w)" 'sent during prune' || return 1
  assert_contains "$(rt_mail_archived w)" 'to the departed' || return 1
  ! rt_mail_filed w | grep -qF 'to the departed' || { echo "dead worker's mail kept"; return 1; }
  rm -rf "$T"
}

# PRUNE HOLDS THE MAILBOX LOCK. A send that lands after prune read the mailbox
# and before it rewrote it must survive the rewrite: prune and the sender take
# the same lock, so the send waits and lands in the rewritten mailbox. The
# archive is a FIFO here, so prune stops between its read and its rewrite -
# holding the lock - until the test reads it, and the send is made then.
test_prune_keeps_mail_sent_while_it_runs() {
  _prune_fixture
  if [ -e "$T/w.db" ]; then _prune_and_send_in_the_store; return; fi
  _prune_departed_reads
  mkfifo "$T/w.archive.jsonl"
  _cel_inbox prune --workspace w --apply >/dev/null 2>&1 & local pruner=$!
  local i
  for i in $(seq 50); do [ "$(_inbox_lock_holders "$T/w.jsonl")" -ge 1 ] && break; sleep 0.1; done
  ( CEL_INBOX_ME=t _cel_inbox send widget-wg-1-live 'sent during prune' --workspace w ) >/dev/null 2>&1 & local sender=$!
  for i in $(seq 50); do [ "$(_inbox_lock_waiters "$T/w.jsonl")" -ge 1 ] && break; sleep 0.1; done
  [ "$(_inbox_lock_waiters "$T/w.jsonl")" -ge 1 ] || { echo "the send did not wait for prune's lock"; kill "$pruner" "$sender"; rm -rf "$T"; return 1; }
  local archived; archived="$(cat "$T/w.archive.jsonl")"
  wait "$pruner" "$sender"
  grep -qF 'sent during prune' "$T/w.jsonl" || { echo "a send made during prune was lost"; rm -rf "$T"; return 1; }
  assert_contains "$archived" "to the departed"
  ! grep -qF 'to the departed' "$T/w.jsonl" || { echo "dead worker's mail kept"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Who holds, and who waits for, the flock on <file>: /proc/locks, by inode.
_inbox_lock_holders() { _inbox_proc_locks "$1" '[0-9]+: FLOCK'; }
_inbox_lock_waiters() { _inbox_proc_locks "$1" '[0-9]+: +-> FLOCK'; }
_inbox_proc_locks() { # <file> <line-start-regex>
  local ino; ino="$(stat -c %i "$1" 2>/dev/null)" || { printf 0; return 0; }
  grep -cE "^$2 .*:$ino " /proc/locks || true
}

# A PRODUCT orchestrator stands in <ws>/products/<p>, not in a repo checkout,
# and reads <p>-orch, never root's mailbox. Identity still comes from the
# PATH: no workspace.yaml lookup, no env plumbing.

_inbox_ws_fixture() { # a workspace dir with a product and a repo, in $IT
  IT="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$IT/"
  mkdir -p "$IT/products/bundle/notes" "$IT/repos/lone"
}
test_inbox_me_is_the_product_orchestrator_under_products() {
  _inbox_ws_fixture
  assert_eq "$(cd "$IT/products/bundle" && _cel_inbox whoami)" "bundle-orch"
  assert_eq "$(cd "$IT/products/bundle/notes" && _cel_inbox whoami)" "bundle-orch"
  rm -rf "$IT"
}
test_inbox_me_still_knows_repos_and_root() {
  _inbox_ws_fixture
  assert_eq "$(cd "$IT/repos/lone" && _cel_inbox whoami)" "lone-orch"
  assert_eq "$(cd "$IT" && _cel_inbox whoami)" "root"
  rm -rf "$IT"
}
# A product's lead stands in <ws>/.cel/products/<p>/lead and reads <p>-lead
# - never root's mailbox, even with its CEL_INBOX_ME lost. The product's own
# .cel folder beside it is still root's, as before.
test_inbox_me_is_the_products_lead_in_its_directory() {
  _inbox_ws_fixture
  mkdir -p "$IT/.cel/products/bundle/lead/drafts"
  assert_eq "$(cd "$IT/.cel/products/bundle/lead" && CEL_INBOX_ME='' _cel_inbox whoami)" "bundle-lead" || { rm -rf "$IT"; return 1; }
  assert_eq "$(cd "$IT/.cel/products/bundle/lead/drafts" && CEL_INBOX_ME='' _cel_inbox whoami)" "bundle-lead" || { rm -rf "$IT"; return 1; }
  assert_eq "$(cd "$IT/.cel/products/bundle" && CEL_INBOX_ME='' _cel_inbox whoami)" "root" || { rm -rf "$IT"; return 1; }
  rm -rf "$IT"
}

# Core's mailbox IS root: from its directory or its launch role it reads root.
test_inbox_me_is_root_for_core() {
  local C; C="$(mktemp -d)"; mkdir -p "$C/sub"
  assert_eq "$(CEL_INBOX_ME='' CEL_ROLE='' CEL_CORE_DIR="$C" bash -c 'cd "$1/sub"; "$2/bin/cel" inbox whoami' _ "$C" "$CEL_ROOT")" "root"
  assert_eq "$(CEL_INBOX_ME='' CEL_ROLE=core "$CEL_ROOT/bin/cel" inbox whoami)" "root"
  rm -rf "$C"
}
test_mail_to_core_lands_in_roots_mailbox() {
  _inbox_sandbox
  ( CEL_INBOX_ME=t _cel_inbox send core "for the coordinator" --workspace demo ) >/dev/null 2>&1
  assert_eq "$(rt_mail_filed demo | jq -r .to)" root
  assert_contains "$(CEL_INBOX_ME=root _cel_inbox read --for root --workspace demo)" "for the coordinator"
  rm -rf "$CEL_INBOX_DIR"
}

# TWO READERS OF ONE MAILBOX MUST NOT SHARE A CURSOR. "root" is the address
# orchestrators escalate to - the top, whoever is listening - and both a
# standing reader (core) and a monitor read it. One cursor between them means
# whichever looked first consumed the other's mail.
test_inbox_cursors_are_per_reader() {
  rt_mail_cannot_switch "checks the cursor files by name on disk" && return 0
  _inbox_sandbox
  ( CEL_INBOX_ME=root _cel_inbox send root "a question" --from games-orch --workspace demo ) >/dev/null 2>&1
  assert_contains "$(CEL_INBOX_ME=root _cel_inbox read --for root --workspace demo)" "a question"
  [ -f "$CEL_INBOX_DIR/demo.root.cursor" ] || { echo "no recipient cursor"; return 1; }
  assert_eq "$(CEL_INBOX_ME=root _cel_inbox read --for root --workspace demo)" ""
  # a monitor reads the same mailbox and still sees it, on its own cursor
  assert_contains "$(CEL_INBOX_ME=monitor _cel_inbox read --for root --workspace demo)" "a question"
  [ -f "$CEL_INBOX_DIR/demo.root.monitor.cursor" ] || { echo "no per-reader cursor"; return 1; }
  assert_eq "$(CEL_INBOX_ME=monitor _cel_inbox read --for root --workspace demo)" ""
  assert_eq "$(CEL_INBOX_ME=monitor _cel_inbox count --for root --workspace demo)" "0"
  rm -rf "$CEL_INBOX_DIR"
}

_inbox_registry_fixture() { # two registered workspaces, mail in each
  _inbox_sandbox; export CEL_INBOX_DIR
  REG="$(mktemp -d)"; export CEL_REGISTRY="$REG/registry.yaml"
  mkdir -p "$REG/alpha" "$REG/beta"
  printf 'workspaces:\n  alpha:\n    path: %s\n  beta:\n    path: %s\n' "$REG/alpha" "$REG/beta" > "$CEL_REGISTRY"
}
test_inbox_read_all_workspaces_prefixes_every_line() {
  _inbox_registry_fixture
  ( CEL_INBOX_ME=t _cel_inbox send root "from alpha" --workspace alpha ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send root "from beta"  --workspace beta  ) >/dev/null 2>&1
  local out; out="$(CEL_INBOX_ME=monitor _cel_inbox read --for root --all-workspaces)"
  assert_contains "$out" "[alpha]"
  assert_contains "$out" "from alpha"
  assert_contains "$out" "[beta]"
  assert_contains "$out" "from beta"
  rm -rf "$CEL_INBOX_DIR" "$REG"
}
test_inbox_count_all_workspaces_sums_every_mailbox() {
  _inbox_registry_fixture
  ( CEL_INBOX_ME=t _cel_inbox send root "one" --workspace alpha ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send root "two" --workspace beta  ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send root "three" --workspace beta ) >/dev/null 2>&1
  assert_eq "$(CEL_INBOX_ME=monitor _cel_inbox count --for root --all-workspaces)" "3"
  rm -rf "$CEL_INBOX_DIR" "$REG"
}
# A decision landing in one workspace must not wait for the operator to be on
# that tab: core tails every mailbox at once.
# The watch is this shell's own child (not double-forked), so it stays under
# the suite and reads CEL_PROC_DIR: an empty process root says no agent is
# above it, wherever the suite itself runs.
test_inbox_watch_all_workspaces_sees_a_new_line_from_either() {
  _inbox_registry_fixture
  local out P pid got; out="$(mktemp)"; P="$(mktemp -d)"
  CEL_PROC_DIR="$P" CEL_INBOX_ME=monitor CEL_INBOX_NOTIFY=0 timeout 5 "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces > "$out" 2>/dev/null &
  pid=$!
  sleep 1.5
  ( CEL_INBOX_ME=t _cel_inbox send root "late news" --workspace beta ) >/dev/null 2>&1
  sleep 2
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  got="$(cat "$out")"
  rm -f "$out"; rm -rf "$P" "$CEL_INBOX_DIR" "$REG"
  assert_contains "$got" "late news" || return 1
  assert_contains "$got" "[beta]"
}

# ...and the same watch under an agent's launch (a fixture proc root whose
# ancestor is w1's) is refused: root's mailbox is not that agent's.
test_inbox_watch_all_workspaces_under_an_agent_is_refused() {
  _inbox_registry_fixture
  local P out; P="$(mktemp -d)"
  out="$(mkdir -p "$P/$BASHPID" "$P/4242"
    printf '%s\0' CEL_ROLE=solo CEL_INBOX_ME=w1 > "$P/4242/environ"
    printf '4242 (omp) S 1 1 1' > "$P/4242/stat"
    printf '%s\0' HOME=/h > "$P/$BASHPID/environ"
    printf '%s (bash) S 4242 1 1' "$BASHPID" > "$P/$BASHPID/stat"
    # cel's parent must be this subshell (the fixture's $BASHPID), so no
    # timeout(1) in between; a watchdog stops a watch that is not refused
    CEL_PROC_DIR="$P" CEL_INBOX_ME=monitor CEL_INBOX_NOTIFY=0 "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces 2>&1 &
    c=$!; ( sleep 5; kill "$c" ) >/dev/null 2>&1 & w=$!
    wait "$c"; rc=$?; kill "$w" 2>/dev/null; echo "rc=$rc")"
  rm -rf "$P" "$CEL_INBOX_DIR" "$REG"
  assert_contains "$out" "mailbox root is not this agent's (w1)" || return 1
  assert_contains "$out" "rc=1"
}

# A decision or a blocker is the only mail worth interrupting a human for.
_inbox_notify_fixture() {
  _inbox_sandbox; export CEL_INBOX_DIR
  NB="$(mktemp -d)"; export PATH="$NB:$PATH" HERDR_ENV=1
  export NB_LOG="$NB/log"; : > "$NB_LOG"
  cat > "$NB/herdr" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$NB_LOG"
EOS
  chmod +x "$NB/herdr"
}
_inbox_watch_then_send() { # <kind> <notify>
  CEL_INBOX_ME=root CEL_INBOX_NOTIFY="$2" timeout 5 "$CEL_ROOT/bin/cel" inbox watch --for root --workspace demo >/dev/null 2>&1 &
  local watcher=$!
  sleep 1.5
  ( CEL_INBOX_ME=t _cel_inbox send root "needs you" --kind "$1" --workspace demo ) >/dev/null 2>&1
  sleep 2
  # the watch ends before the test leaves: a store read may still create its files in this folder
  kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null || true
}
test_watch_raises_a_notification_for_a_decision_only() {
  _inbox_notify_fixture
  _inbox_watch_then_send decision 1
  assert_contains "$(cat "$NB_LOG")" "notification show"
  : > "$NB_LOG"
  _inbox_watch_then_send status 1
  assert_eq "$(cat "$NB_LOG")" ""
  rm -rf "$NB" "$CEL_INBOX_DIR"
}
test_watch_notifications_can_be_switched_off() {
  _inbox_notify_fixture
  _inbox_watch_then_send decision 0
  assert_eq "$(cat "$NB_LOG")" ""
  rm -rf "$NB" "$CEL_INBOX_DIR"
}

# A notice never holds the watcher: herdr runs beside it, so a herdr that
# hangs leaves TERM working (130, at once) and new mail still announced,
# and the hung notice goes with the watcher, its whole process group.
test_a_hung_notice_does_not_hold_the_watch() {
  _inbox_notify_fixture
  cat > "$NB/herdr" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$NB_LOG"
sleep 300
EOS
  local out; out="$(mktemp)"
  CEL_INBOX_ME=root "$CEL_ROOT/bin/cel" inbox watch --for root --workspace demo > "$out" 2>/dev/null &
  local w=$!
  sleep 1
  ( CEL_INBOX_ME=t _cel_inbox send root "needs you" --kind decision --workspace demo ) >/dev/null 2>&1
  sleep 1
  ( CEL_INBOX_ME=t _cel_inbox send root "and this" --kind status --workspace demo ) >/dev/null 2>&1
  sleep 1
  local hung; hung="$(head -1 "$NB_LOG")"
  assert_contains "$(cat "$out")" "and this" || { kill -9 "$w" "$hung" 2>/dev/null; return 1; }
  local rc=0 t0=$SECONDS
  kill -TERM "$w"; wait "$w" || rc=$?
  assert_eq "$rc" "130" || return 1
  [ $((SECONDS - t0)) -le 2 ] || { echo "TERM took $((SECONDS - t0))s"; return 1; }
  sleep 0.2
  assert_fails kill -0 "$hung" || { kill -9 "$hung" 2>/dev/null; return 1; }
  rm -rf "$NB" "$CEL_INBOX_DIR" "$out"
}

# A ROUTED DECISION WAKES ITS OWN PEOPLE ONLY (spec B.4). A login whose me:
# is on the route is notified; one whose me: is not stays quiet; an unrouted
# decision, or a login that names no person, is notified as before.
test_watch_notifies_a_routed_decision_only_to_its_people() {
  _inbox_notify_fixture
  local W; W="$(mktemp -d)"
  export CEL_REGISTRY="$W/registry.yaml"
  printf 'workspaces:\n  demo: {path: "%s/demo"}\n' "$W" > "$CEL_REGISTRY"
  mkdir -p "$W/demo"; printf 'name: demo\n' > "$W/demo/workspace.yaml"
  _watch_one() { # <decision-json>: appended under a running watch
    ( CEL_INBOX_ME=root timeout 4 "$CEL_ROOT/bin/cel" inbox watch --for root --workspace demo >/dev/null 2>&1 & )
    sleep 1.5
    printf '%s\n' "$1" | "$CEL_ROOT/bin/cel" inbox append --workspace demo
    sleep 1.5
  }
  local routed='{"id":"1","to":"root","from":"atlas-orch","kind":"decision","message":"qa q","route":{"role":"qa","product":"atlas","people":["jo","kim"]}}'
  local open='{"id":"2","to":"root","from":"atlas-orch","kind":"decision","message":"anyone"}'
  printf 'me: ann\n' > "$W/demo/workspace.local.yaml"
  _watch_one "$routed"
  assert_eq "$(cat "$NB_LOG")" "" || { rm -rf "$NB" "$CEL_INBOX_DIR" "$W"; return 1; }
  _watch_one "$open"
  assert_contains "$(cat "$NB_LOG")" "notification show" || { rm -rf "$NB" "$CEL_INBOX_DIR" "$W"; return 1; }
  : > "$NB_LOG"; printf 'me: kim\n' > "$W/demo/workspace.local.yaml"
  _watch_one "$routed"
  assert_contains "$(cat "$NB_LOG")" "notification show" || { rm -rf "$NB" "$CEL_INBOX_DIR" "$W"; return 1; }
  : > "$NB_LOG"; rm -f "$W/demo/workspace.local.yaml"
  _watch_one "$routed"
  assert_contains "$(cat "$NB_LOG")" "notification show" || { rm -rf "$NB" "$CEL_INBOX_DIR" "$W"; return 1; }
  rm -rf "$NB" "$CEL_INBOX_DIR" "$W"
}

# Core has no cwd to derive a workspace from, so every cel-linear
# subcommand takes --workspace and resolves the key from THAT workspace's
# env.local rather than from whatever the pane's shell happened to inherit.
test_cel_linear_workspace_flag_loads_that_workspaces_key() {
  local T; T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" TMPDIR="$T" PATH="$T:$PATH"
  export LINEAR_TEST_DIR="$T" LINEAR_API_URL=https://linear.invalid/graphql
  unset LINEAR_API_KEY
  mkdir -p "$T/gadget"
  cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/gadget/"
  printf 'export LINEAR_API_KEY=key-from-gadget\n' > "$T/gadget/env.local"
  printf 'workspaces:\n  gadget:\n    path: %s\n' "$T/gadget" > "$CEL_REGISTRY"
  cat > "$T/curl" <<'EOS'
#!/usr/bin/env bash
set -eu
while [ $# -gt 0 ]; do
  case "$1" in -H) case "$2" in @*) cat "${2#@}" > "$LINEAR_TEST_DIR/header";; esac; shift 2;; *) shift;; esac
done
cat >/dev/null
printf '{"data":{"viewer":{"name":"Example"}}}'
EOS
  chmod +x "$T/curl"
  ( cd "$T" && "$CEL_ROOT/core/skills/linear/bin/cel-linear" me --workspace gadget ) >/dev/null 2>&1
  assert_eq "$(cat "$T/header")" 'Authorization: key-from-gadget'
  rm -rf "$T"
}

# --- rollup: one open item per condition --------------------------------------
# A fingerprint makes a repeat an UPDATE on the item that is already open
# rather than another item nobody will read.
_inbox_raw() { # <ws> <id> <ts> <from> <kind> <message>
  jq -nc --arg id "$2" --arg ts "$3" --arg from "$4" --arg kind "$5" --arg msg "$6" \
    '{id:$id, ts:$ts, to:"root", from:$from, kind:$kind, message:$msg}' | "$CEL_ROOT/bin/cel" inbox append --workspace "$1"
}

test_a_fingerprint_rolls_a_repeat_into_the_open_item() {
  _inbox_sandbox
  local a b
  a="$(_cel_inbox send root "deepseek credit is -0.24 (floor 1)" --from steward --kind blocked --fp quota-dry-deepseek --workspace demo 2>/dev/null)"
  b="$(_cel_inbox send root "deepseek credit is -0.31 (floor 1)" --from steward --kind blocked --fp quota-dry-deepseek --workspace demo 2>/dev/null)"
  # the repeat reports the id it rolled into, not a new one
  assert_eq "$b" "$a"
  local open; open="$(_cel_inbox open --for root --workspace demo)"
  assert_eq "$(printf '%s\n' "$open" | wc -l)" "1"
  assert_contains "$open" "×2, last "
  assert_contains "$open" "blocked from steward"
  local j; j="$(_cel_inbox open --for root --workspace demo --json)"
  assert_eq "$(printf '%s' "$j" | jq -r .count)" "2"
  assert_eq "$(printf '%s' "$j" | jq -r .last_ts)" \
    "$(rt_mail_filed demo | jq -r 'select(.kind == "update") | .ts' | tail -1)"
  # resolving the item takes its updates with it
  _cel_inbox resolve "$a" --by steward --workspace demo >/dev/null 2>&1
  assert_eq "$(_cel_inbox open --for root --workspace demo)" ""
  rm -rf "$CEL_INBOX_DIR"
}

# An update is ONE new line to the reader: the bell still rings, once per
# tick, rather than twelve rows deep.
test_read_shows_an_update_as_one_line_not_a_second_item() {
  _inbox_sandbox
  _cel_inbox send root "deepseek credit is -0.24" --from steward --kind blocked --fp quota-dry-deepseek --workspace demo >/dev/null 2>&1
  _cel_inbox send root "deepseek credit is -0.31" --from steward --kind blocked --fp quota-dry-deepseek --workspace demo >/dev/null 2>&1
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "2"
  local out; out="$(_cel_inbox read --for root --workspace demo)"
  assert_eq "$(printf '%s\n' "$out" | wc -l)" "2"
  assert_contains "$out" "↻ steward (1 new, 2 since "
  assert_eq "$(_cel_inbox count --for root --workspace demo)" "0"
  rm -rf "$CEL_INBOX_DIR"
}

# The number beside a repeat is what is NEW to its reader (b232); the total says when it began. One notice after
# weeks of old ones was read as 52 in 17 minutes.
_inbox_update() { # <id> <ts> <message>: a repeat of item 100
  jq -nc --arg id "$1" --arg ts "$2" --arg m "$3" \
    '{id:$id, ts:$ts, to:"root", from:"steward", kind:"update", ref:"100", message:$m}' | "$CEL_ROOT/bin/cel" inbox append --workspace demo
}
test_a_repeat_counts_what_is_new_and_dates_its_total() {
  _inbox_sandbox
  local i out
  _inbox_raw demo 100 2026-11-15T09:00:00+11:00 steward blocked "a server"
  for i in $(seq 101 152); do _inbox_update "$i" 2026-12-01T09:00:00+11:00 "old $i"; done
  _cel_inbox read --for root --workspace demo >/dev/null 2>&1
  _inbox_update 153 2026-12-22T13:54:00+11:00 "one more"
  out="$(_cel_inbox read --for root --workspace demo)"
  assert_eq "$out" "↻ steward (1 new, 54 since 15 Nov): one more" || return
  for i in 1 2 3 4 5; do _inbox_update "20$i" 2026-12-22T14:00:00+11:00 "again $i"; done
  out="$(_cel_inbox read --for root --workspace demo)"
  assert_eq "$(printf '%s\n' "$out" | wc -l)" 5 || return
  assert_eq "$(printf '%s\n' "$out" | tail -1)" "↻ steward (5 of 5 new, 59 since 15 Nov): again 5" || return
  # a look has nothing new to count
  assert_contains "$(_cel_inbox read --all --for root --workspace demo)" "↻ steward (59 since 15 Nov): again 5" || return
  rm -rf "$CEL_INBOX_DIR"
}

# --- bulk resolve -------------------------------------------------------------
_resolve_all_fixture() {
  _inbox_sandbox
  _inbox_raw demo 100 "$(date -Is -d '10 hours ago')" steward blocked "quota is dry"
  _inbox_raw demo 200 "$(date -Is)"                    steward blocked "a stalled worker"
  _inbox_raw demo 300 "$(date -Is)"                    bundle-orch decision "ship v2 or wait?"
}
test_resolve_all_narrows_by_sender() {
  _resolve_all_fixture
  local out; out="$(_cel_inbox resolve --all --from steward --for root --by human --workspace demo 2>&1)"
  assert_contains "$out" "resolved 2"
  local open; open="$(_cel_inbox open --for root --workspace demo)"
  assert_contains "$open" "ship v2 or wait?"
  assert_eq "$(printf '%s\n' "$open" | wc -l)" "1"
  rm -rf "$CEL_INBOX_DIR"
}
test_resolve_all_narrows_by_matching_kind_and_age() {
  _resolve_all_fixture
  assert_contains "$(_cel_inbox resolve --all --matching "stalled" --for root --by human --workspace demo 2>&1)" "resolved 1"
  assert_contains "$(_cel_inbox open --for root --workspace demo)" "quota is dry"
  _resolve_all_fixture
  assert_contains "$(_cel_inbox resolve --all --kind decision --for root --by human --workspace demo 2>&1)" "resolved 1"
  assert_contains "$(_cel_inbox open --for root --workspace demo)" "quota is dry"
  _resolve_all_fixture
  assert_contains "$(_cel_inbox resolve --all --older-than 5 --for root --by human --workspace demo 2>&1)" "resolved 1"
  assert_contains "$(_cel_inbox open --for root --workspace demo)" "a stalled worker"
  rm -rf "$CEL_INBOX_DIR"
}
# No filter is allowed and means everything open for the reader - the count is
# printed, so the operator sees what one line just did.
test_resolve_all_with_no_filter_clears_the_reader() {
  _resolve_all_fixture
  assert_contains "$(_cel_inbox resolve --all --for root --by human --workspace demo 2>&1)" "resolved 3"
  assert_eq "$(_cel_inbox open --for root --workspace demo)" ""
  rm -rf "$CEL_INBOX_DIR"
}
# An update is not a separate thing to resolve: it goes with its item.
test_resolve_all_counts_a_rolled_up_item_once() {
  _inbox_sandbox
  _cel_inbox send root "dry" --from steward --kind blocked --fp q --workspace demo >/dev/null 2>&1
  _cel_inbox send root "dry" --from steward --kind blocked --fp q --workspace demo >/dev/null 2>&1
  assert_contains "$(_cel_inbox resolve --all --from steward --for root --by human --workspace demo 2>&1)" "resolved 1"
  assert_eq "$(_cel_inbox open --for root --workspace demo)" ""
  rm -rf "$CEL_INBOX_DIR"
}

# Holds the lock every writer of <ws>'s mail takes, in a live process, until $HELD is killed: the file's flock, or the
# store's own write lock once the workspace is switched.
# THE HOLDER IS A LIVE PROCESS. The kernel lists a lock by its owner, and a fence's pid namespace
# does not list one whose owner has exited (an fd-form `flock` ends at once), so the waiters
# queued behind it would not be counted. `flock -o` keeps the descriptor with the flock process
# alone: killing it frees the mailbox.
_hold_mail() { # <ws>
  local i held="$CEL_INBOX_DIR/held"
  if [ ! -e "$CEL_INBOX_DIR/$1.db" ]; then flock -o "$CEL_INBOX_DIR/$1.jsonl" sleep 300 & HELD=$!; return 0; fi
  python3 - "$CEL_INBOX_DIR/$1.db" "$held" <<'PY' &
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("BEGIN IMMEDIATE")
open(sys.argv[2], "w").close()
time.sleep(300)
PY
  HELD=$!
  for i in $(seq 100); do [ -e "$held" ] && return 0; sleep 0.1; done
  echo "the store's lock was not taken"; kill "$HELD"; return 1
}

# --- resolvers racing ----------------------------------------------------------
# Two identical resolvers run at once against one mailbox. The test holds the
# mailbox lock until both are waiting on a lock (the kernel's /proc/locks
# says so): a resolve takes `cel decide`'s <ws>.decide.lock first, so one
# waits there and the other, holding it, waits for the mailbox. A resolver
# that chose its items before taking the locks has chosen them by then, so
# the race the locks prevent is forced every run. Statuses land in
# race.a/race.b, output in race.{a,b}.out.
_resolve_race() { # <cel inbox resolve args...>
  local who i
  local -a pids=()
  _hold_mail demo || return 1
  for who in a b; do
    ( rc=0; ( _cel_inbox resolve "$@" ) > "$CEL_INBOX_DIR/race.$who.out" 2>&1 || rc=$?
      printf '%s' "$rc" > "$CEL_INBOX_DIR/race.$who" ) &
    pids+=("$!")
  done
  # The store's lock is not in /proc/locks as a flock: there, one waiting for decide's lock says the other has it.
  _waiting() {
    local d; d="$(_inbox_lock_waiters "$CEL_INBOX_DIR/demo.decide.lock")"
    if [ -e "$CEL_INBOX_DIR/demo.db" ]; then echo $((d * 2)); else echo $((d + $(_inbox_lock_waiters "$CEL_INBOX_DIR/demo.jsonl"))); fi
  }
  for i in $(seq 300); do [ "$(_waiting)" -ge 2 ] && break; sleep 0.1; done
  if [ "$(_waiting)" -lt 2 ]; then
    echo "a resolver never reached the locks"; kill "$HELD"; wait "$HELD" 2>/dev/null || true; wait "${pids[@]}"; return 1
  fi
  kill "$HELD"; wait "$HELD" 2>/dev/null || true
  wait "${pids[@]}"
}
test_concurrent_bulk_resolves_close_each_item_exactly_once() {
  _resolve_all_fixture
  _resolve_race --all --for root --by human --workspace demo
  assert_eq "$(rt_mail_filed demo | jq -r 'select(.kind == "resolution") | .ref' | sort | tr '\n' ' ')" "100 200 300 "
  assert_eq "$(cat "$CEL_INBOX_DIR/race.a" "$CEL_INBOX_DIR/race.b")" "00"
  local outs; outs="$(cat "$CEL_INBOX_DIR/race.a.out" "$CEL_INBOX_DIR/race.b.out")"
  assert_contains "$outs" "resolved 3"
  assert_contains "$outs" "resolved 0"
  assert_eq "$(_cel_inbox open --for root --workspace demo)" ""
  rm -rf "$CEL_INBOX_DIR"
}
test_concurrent_resolves_of_one_item_close_it_once() {
  _inbox_sandbox
  local a; a="$(_cel_inbox send root "q" --kind decision --workspace demo 2>/dev/null)"
  _resolve_race "$a" --by human --workspace demo
  assert_eq "$(rt_mail_filed demo | jq -c --arg a "$a" 'select(.kind == "resolution" and .ref == $a)' | wc -l | tr -d ' ')" "1"
  assert_eq "$(cat "$CEL_INBOX_DIR/race.a" "$CEL_INBOX_DIR/race.b" | fold -w1 | sort | tr -d '\n')" "01"
  assert_contains "$(cat "$CEL_INBOX_DIR/race.a.out" "$CEL_INBOX_DIR/race.b.out")" "already resolved"
  rm -rf "$CEL_INBOX_DIR"
}

# A chain (or a human) must be able to see everything waiting in ONE call.
test_inbox_open_all_workspaces_prefixes_every_line() {
  _inbox_registry_fixture
  ( CEL_INBOX_ME=t _cel_inbox send root "alpha question" --kind decision --workspace alpha ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send root "beta blocker"   --kind blocked  --workspace beta  ) >/dev/null 2>&1
  local out; out="$(CEL_INBOX_ME=monitor _cel_inbox open --for root --all-workspaces)"
  assert_contains "$out" "[alpha]"
  assert_contains "$out" "alpha question"
  assert_contains "$out" "[beta]"
  assert_contains "$out" "beta blocker"
  rm -rf "$CEL_INBOX_DIR" "$REG"
}

# --- root is a mailbox nobody has to read ---------------------------------
#
# Status stops being mail, a mailbox with no reader is a fault, and what is
# left gets ranked. NOTHING HERE DELETES A MESSAGE, so the tests below check
# the file is exactly as long as it was.
_inbox_lines() { rt_mail_filed "${1:-demo}" | wc -l; }

# Status to root warns rather than refusing: a role file may still send it,
# so the message is delivered and the sender is told.
test_status_to_root_warns_and_still_delivers() {
  _inbox_sandbox
  local err
  err="$( ( _cel_inbox send root "widget: ABC-9 landed" --from widget-orch --workspace demo >/dev/null ) 2>&1 )"
  assert_contains "$err" "status to root is not read by anyone; the PRs and cel fleet already carry it"
  assert_contains "$(_cel_inbox read --for root --workspace demo)" "widget: ABC-9 landed"
  local n; n="$(_inbox_lines)"
  err="$( ( _cel_inbox send root "ship or hold?" --kind decision --workspace demo >/dev/null ) 2>&1 )"
  case "$err" in *"not read by anyone"*) echo "warned about a decision"; return 1;; esac
  err="$( ( _cel_inbox send widget-orch "ABC-9 landed" --workspace demo >/dev/null ) 2>&1 )"
  case "$err" in *"not read by anyone"*) echo "warned about a non-root recipient"; return 1;; esac
  assert_eq "$(_inbox_lines)" "$((n + 2))"
  rm -rf "$CEL_INBOX_DIR"
}

# WHO IS ALIVE TO READ IT. A live pane whose alias matches the mailbox, or
# nobody - and "nobody" is what turns an unread escalation into a fault
# instead of silence.
_inbox_reader_fixture() {
  _inbox_sandbox
  RB="$(mktemp -d)"; PATH="$RB:$PATH"; export PATH
  export CEL_PROC_DIR="$RB/proc"; mkdir -p "$CEL_PROC_DIR"
  cat > "$RB/herdr" <<'EOS'
#!/usr/bin/env bash
[ -n "${STUB_AGENTS:-}" ] || STUB_AGENTS='"'"'{"result":{"agents":[]}}'"'"'
printf '%s\n' "$STUB_AGENTS"
EOS
  chmod +x "$RB/herdr"
  export STUB_AGENTS='{"result":{"agents":[]}}'
}

# who `cel inbox mail` says is alive to read <mailbox> in alpha
_inbox_reader() { _cel_inbox mail --for "$1" --workspace alpha | jq -r .reader; }

test_inbox_reader_of_sees_a_pane_or_nobody() {
  _inbox_reader_fixture
  assert_eq "$(_inbox_reader root)" ""
  export STUB_AGENTS='{"result":{"agents":[{"name":"core"}]}}'
  assert_eq "$(_inbox_reader root)" "core"
  export STUB_AGENTS='{"result":{"agents":[{"name":"widget-orch"}]}}'
  assert_eq "$(_inbox_reader widget-orch)" "widget-orch"
  assert_eq "$(_inbox_reader root)" ""
  rm -rf "$RB" "$CEL_INBOX_DIR"
}

# A live `core` pane reads root's mail in every workspace.
test_inbox_reader_of_root_is_a_live_core() {
  _inbox_reader_fixture
  export STUB_AGENTS='{"result":{"agents":[{"name":"core"}]}}'
  assert_eq "$(_inbox_reader root)" "core"
  assert_eq "$(_inbox_reader widget-orch)" ""
  rm -rf "$RB" "$CEL_INBOX_DIR"
}

# An escalation cannot wait either: it raises a notification like a decision.
test_watch_raises_a_notification_for_an_escalation_too() {
  _inbox_notify_fixture
  _inbox_watch_then_send escalation 1
  assert_contains "$(cat "$NB_LOG")" "notification show"
  rm -rf "$NB" "$CEL_INBOX_DIR"
}

# --- ranking what is left ---------------------------------------------------
# The model supplies ONE thing: a level per message. Counts, ages, ordering
# and the cut are the code's, so an unreachable model degrades to the kind
# defaults rather than losing messages.
_triage_fixture() {
  _inbox_sandbox
  TB="$(mktemp -d)"
  export CEL_TRIAGE_CACHE="$TB/cache" CEL_TRIAGE_CALLS="$TB/calls" CEL_TRIAGE_POST="$TB/post"
  : > "$CEL_TRIAGE_CALLS"
  # The stub answers from the message text itself: LEVEL<n> is the level it
  # returns and UNSURE drops the confidence under the floor, so one fixture
  # drives every ranking assertion below.
  cat > "$TB/post" <<'EOS'
#!/usr/bin/env bash
body="$(cat)"
printf '%s\n' "$body" >> "$CEL_TRIAGE_CALLS"
# the live shape, verified against the endpoint on 2026-09-19: a `score`
# answer carries a fractional score, a probability per level and a confidence
printf '%s' "$body" | jq -c '{answers: (.questions | to_entries
  | map({key: .key, value: {
      type: "score",
      score: ((.value.instructions | capture("LEVEL(?<n>[0-9])") | .n | tonumber)),
      confidence: (if (.value.instructions | test("UNSURE")) then 0.1 else 0.9 end)}})
  | from_entries)}'
EOS
  chmod +x "$TB/post"
}
_triage_send() { # <kind> <text>
  ( _cel_inbox send root "$2" --kind "$1" --from widget-orch --workspace demo ) >/dev/null 2>&1
}
# the reader's unread mail as `cel inbox open --ranked` ranks it, one JSON line each
_triage_ranked() { _cel_inbox open --for root --workspace demo --ranked --json; }

test_triage_orders_the_unread_by_the_models_level() {
  _triage_fixture
  _triage_send escalation "LEVEL3 the reviewer pane has been dead for two days"
  _triage_send status     "LEVEL1 ABC-9 gate is green"
  _triage_send decision   "LEVEL2 ship the bundle or hold"
  _triage_send status     "LEVEL0 nothing to do here"
  local n; n="$(_inbox_lines)"
  assert_eq "$(_triage_ranked | jq -r '.rank' | tr '\n' ' ')" "3 2 1 0 "
  assert_eq "$(_inbox_lines)" "$n"
  rm -rf "$TB" "$CEL_INBOX_DIR"
}

test_a_below_threshold_answer_keeps_its_kinds_default_rank() {
  _triage_fixture
  _triage_send blocked "UNSURE LEVEL0 the gate cannot run"
  local n; n="$(_inbox_lines)"
  assert_eq "$(_triage_ranked | jq -r '.rank')" "3"
  assert_eq "$(_inbox_lines)" "$n"
  rm -rf "$TB" "$CEL_INBOX_DIR"
}

# A message is scored ONCE. The dashboard polls every few seconds; a score per
# draw is a provider bill per operator per day. This holds however the answer
# came back: a confident score AND a below-floor one are each asked about at
# most once, because the fallback is remembered too - the model stays unsure
# about the same messages, so an uncached unsure answer would re-post forever.
test_a_message_is_scored_once_however_often_it_is_drawn() {
  _triage_fixture
  _triage_send decision "LEVEL2 ship the bundle or hold"
  _triage_send blocked  "UNSURE LEVEL0 the gate cannot run"
  _triage_ranked >/dev/null
  _triage_ranked >/dev/null
  _triage_ranked >/dev/null
  assert_eq "$(grep -c . "$CEL_TRIAGE_CALLS")" "1"
  # the below-floor message still keeps its kind's default, not a stale re-ask
  assert_eq "$(_triage_ranked | jq -r 'select(.kind=="blocked") | .rank')" "3"
  assert_eq "$(grep -c . "$CEL_TRIAGE_CALLS")" "1"
  rm -rf "$TB" "$CEL_INBOX_DIR"
}

# An unreachable OR FAILING model is the kind-default ordering, not an error
# and not a loss - and it is asked at most ONCE, not per redraw: a failed post
# records the fallback for every pending id so the next draw reads the cache.
test_an_unreachable_model_falls_back_to_the_kind_defaults() {
  _triage_fixture
  # a model that is reached but FAILS: it logs one line per attempt, then
  # errors. (Consume stdin and log a fixed marker - appending the raw body has
  # no trailing newline, so repeated calls would fold into one line and hide a
  # re-post.)
  cat > "$TB/failing" <<'EOS'
#!/usr/bin/env bash
cat >/dev/null
printf 'call\n' >> "$CEL_TRIAGE_CALLS"
exit 1
EOS
  chmod +x "$TB/failing"
  export CEL_TRIAGE_POST="$TB/failing"
  _triage_send status  "LEVEL3 a status message"
  _triage_send blocked "LEVEL0 a blocker"
  local n; n="$(_inbox_lines)"
  assert_eq "$(_triage_ranked | jq -r '.rank' | tr '\n' ' ')" "3 0 "
  _triage_ranked >/dev/null
  _triage_ranked >/dev/null
  assert_eq "$(grep -c . "$CEL_TRIAGE_CALLS")" "1"
  assert_eq "$(_inbox_lines)" "$n"
  rm -rf "$TB" "$CEL_INBOX_DIR"
}

test_open_ranked_shows_the_top_three_and_then_how_many_more() {
  _triage_fixture
  _triage_send escalation "LEVEL3 the reviewer pane has been dead for two days"
  _triage_send decision   "LEVEL2 ship the bundle or hold"
  _triage_send status     "LEVEL1 ABC-9 gate is green"
  _triage_send status     "LEVEL0 nothing to do here"
  _triage_send status     "LEVEL0 nothing to do here either"
  local n out; n="$(_inbox_lines)"
  out="$(_cel_inbox open --for root --workspace demo --ranked)"
  assert_contains "$out" "the reviewer pane has been dead"
  assert_contains "$out" "ship the bundle or hold"
  assert_contains "$out" "and 2 more"
  case "$out" in *"nothing to do here either"*) echo "showed past the cut"; return 1;; esac
  assert_eq "$(_inbox_lines)" "$n"
  rm -rf "$TB" "$CEL_INBOX_DIR"
}
# A corrupt mailbox ranks as unknown, never as nothing waiting: `open
# --ranked` fails naming the file and asks the model nothing - the same
# answer `open` gives for it.
test_triage_of_a_corrupt_mailbox_fails_naming_it_instead_of_ranking_nothing() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _triage_fixture
  _triage_send blocked "LEVEL3 the gate cannot run"
  local f="$CEL_INBOX_DIR/demo.jsonl" out rc=0 sum
  printf '{"id":"9' >> "$f"
  sum="$(cksum < "$f")"
  local j
  for j in "" --json; do
    rc=0; out="$(_cel_inbox open --for root --workspace demo --ranked $j 2>"$TB/err")" || rc=$?
    [ "$rc" -ne 0 ] || { echo "open --ranked $j of a corrupt mailbox exited 0"; rm -rf "$TB" "$CEL_INBOX_DIR"; return 1; }
    assert_eq "$out" "" || { rm -rf "$TB" "$CEL_INBOX_DIR"; return 1; }
    assert_contains "$(cat "$TB/err")" "$f is corrupt" || { rm -rf "$TB" "$CEL_INBOX_DIR"; return 1; }
  done
  assert_eq "$(grep -c . "$CEL_TRIAGE_CALLS")" "0" || { rm -rf "$TB" "$CEL_INBOX_DIR"; return 1; }
  assert_eq "$(cksum < "$f")" "$sum"
  rm -rf "$TB" "$CEL_INBOX_DIR"
}
# In an --all-workspaces ranking a corrupt mailbox does not hide the others'
# mail, and the status says one could not be answered.
test_open_ranked_all_workspaces_ranks_past_a_corrupt_mailbox() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _inbox_registry_fixture
  export CEL_TRIAGE_POST=/bin/false CEL_TRIAGE_CACHE="$CEL_INBOX_DIR/triage-cache"
  ( CEL_INBOX_ME=t _cel_inbox send root "from beta" --workspace beta --kind blocked ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send root "from alpha" --workspace alpha --kind blocked ) >/dev/null 2>&1
  printf '{"id":"9' >> "$CEL_INBOX_DIR/alpha.jsonl"
  local out rc=0
  out="$(_cel_inbox open --for root --all-workspaces --ranked 2>"$CEL_INBOX_DIR/err")" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a ranking with a corrupt mailbox in it exited 0"; return 1; }
  assert_contains "$out" "[beta]"
  assert_contains "$out" "from beta"
  assert_contains "$(cat "$CEL_INBOX_DIR/err")" "$CEL_INBOX_DIR/alpha.jsonl is corrupt"
  rm -rf "$CEL_INBOX_DIR" "$REG"
}

# ---- an empty answer is not the same as an answer that could not be given --
# Three states must not share one output: no mail, mail somewhere else, and
# no mailbox at all (a cwd outside every workspace derives none).

test_inbox_read_outside_any_workspace_refuses_rather_than_reading_empty() {
  _inbox_sandbox; export CEL_INBOX_DIR
  local d rc=0 err; d="$(mktemp -d)"
  err="$( cd "$d" && CEL_INBOX_ME=root _cel_inbox read 2>&1 1>/dev/null )" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a cwd that names no workspace exited 0"; return 1; }
  assert_contains "$err" "no workspace"
  assert_contains "$err" "--workspace"
  assert_contains "$err" "--all-workspaces"
  rc=0
  err="$( cd "$d" && CEL_INBOX_ME=root _cel_inbox count 2>&1 1>/dev/null )" || rc=$?
  [ "$rc" -ne 0 ] || { echo "count exited 0 outside every workspace"; return 1; }
  assert_contains "$err" "--all-workspaces"
  rm -rf "$d" "$CEL_INBOX_DIR"
}

test_inbox_read_with_no_mail_names_the_reader_and_the_workspace() {
  _inbox_sandbox
  ( CEL_INBOX_ME=t _cel_inbox send root "read me" --workspace demo ) >/dev/null 2>&1
  CEL_INBOX_ME=root _cel_inbox read --for root --workspace demo >/dev/null 2>&1
  local rc=0 err
  err="$( CEL_INBOX_ME=root _cel_inbox read --for root --workspace demo 2>&1 1>/dev/null )" || rc=$?
  assert_eq "$rc" "0"
  assert_contains "$err" "root"
  assert_contains "$err" "no unread mail"
  assert_contains "$err" "demo"
  # count says the same thing while keeping stdout a number for its callers
  assert_eq "$(CEL_INBOX_ME=root _cel_inbox count --for root --workspace demo 2>/dev/null)" "0"
  err="$( CEL_INBOX_ME=root _cel_inbox count --for root --workspace demo 2>&1 1>/dev/null )"
  assert_contains "$err" "no unread mail"
  rm -rf "$CEL_INBOX_DIR"
}

# Mail you have, elsewhere, is said without reading the other mailbox - the
# cursor is per reader and must not move for a workspace nobody asked about.
test_inbox_read_says_where_the_mail_is_when_it_is_in_another_workspace() {
  _inbox_registry_fixture
  ( CEL_INBOX_ME=t _cel_inbox send widget-orch "over here" --workspace beta ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send widget-orch "read me" --workspace alpha ) >/dev/null 2>&1
  CEL_INBOX_ME=widget-orch _cel_inbox read --for widget-orch --workspace alpha >/dev/null 2>&1
  local err
  err="$( CEL_INBOX_ME=widget-orch _cel_inbox read --for widget-orch --workspace alpha 2>&1 1>/dev/null )"
  assert_contains "$err" "no unread mail"
  assert_contains "$err" "beta"
  assert_contains "$err" "1"
  # and beta's cursor did not move under a reader who never asked for it
  assert_eq "$(_cel_inbox count --for widget-orch --workspace beta 2>/dev/null)" "1"
  rm -rf "$CEL_INBOX_DIR" "$REG"
}

# Inventing a recipient by typo must not read as calm.
test_inbox_read_for_a_name_no_mailbox_ever_had_is_a_distinct_message() {
  _inbox_sandbox
  ( CEL_INBOX_ME=t _cel_inbox send widget-orch "hello" --workspace demo ) >/dev/null 2>&1
  _cel_inbox read --for widget-orch --workspace demo >/dev/null 2>&1
  local empty typo
  empty="$( _cel_inbox read --for widget-orch --workspace demo 2>&1 1>/dev/null )"
  typo="$( _cel_inbox read --for widgte-orch --workspace demo 2>&1 1>/dev/null )"
  assert_contains "$empty" "no unread mail"
  assert_contains "$typo" "no mailbox"
  [ "$empty" != "$typo" ] || { echo "a typo reads the same as an empty mailbox"; return 1; }
  rm -rf "$CEL_INBOX_DIR"
}

# Core and the steward must be able to tell the three states apart too.
test_inbox_read_json_distinguishes_the_three_states_by_field() {
  _inbox_registry_fixture
  ( CEL_INBOX_ME=t _cel_inbox send widget-orch "over here" --workspace beta ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send widget-orch "read me" --workspace alpha ) >/dev/null 2>&1
  _cel_inbox read --for widget-orch --workspace alpha >/dev/null 2>&1
  local out
  out="$(_cel_inbox read --for widget-orch --workspace alpha --json 2>/dev/null)"
  assert_eq "$(printf '%s' "$out" | jq -r '.state')" "empty"
  assert_eq "$(printf '%s' "$out" | jq -r '.reader')" "widget-orch"
  assert_eq "$(printf '%s' "$out" | jq -r '.workspace')" "alpha"
  assert_eq "$(printf '%s' "$out" | jq -r '.elsewhere[0].workspace')" "beta"
  assert_eq "$(printf '%s' "$out" | jq -r '.elsewhere[0].unread')" "1"
  out="$(_cel_inbox read --for widgte-orch --workspace alpha --json 2>/dev/null)"
  assert_eq "$(printf '%s' "$out" | jq -r '.state')" "no_mailbox"
  local d; d="$(mktemp -d)"
  out="$( cd "$d" && CEL_INBOX_ME=widget-orch _cel_inbox read --json 2>/dev/null )" || true
  assert_eq "$(printf '%s' "$out" | jq -r '.state')" "no_workspace"
  rm -rf "$d" "$CEL_INBOX_DIR" "$REG"
}

# A TYPO IN --workspace IS THE SAME FAULT ONE ARGUMENT TO THE LEFT. root and
# all are addresses that exist before their first message - but
# only in a workspace that exists, so an unknown --workspace is never "no
# unread mail", even for root.
test_inbox_read_does_not_call_an_unregistered_workspace_empty_for_root() {
  _inbox_registry_fixture
  ( CEL_INBOX_ME=t _cel_inbox send root "read me" --workspace alpha ) >/dev/null 2>&1
  CEL_INBOX_ME=root _cel_inbox read --for root --workspace alpha >/dev/null 2>&1
  local real ghost
  real="$( CEL_INBOX_ME=root _cel_inbox read --for root --workspace alpha 2>&1 1>/dev/null )"
  # naming a workspace nobody has registered is non-zero: see the exit-code
  # test below. Captured here for the text, so the status is deliberately let go.
  ghost="$( CEL_INBOX_ME=root _cel_inbox read --for root --workspace ghost-ws 2>&1 1>/dev/null || true )"
  assert_contains "$real" "no unread mail"
  case "$ghost" in *"no unread mail"*) echo "an unregistered workspace read as an empty mailbox"; return 1;; esac
  assert_contains "$ghost" "ghost-ws"
  # every reader identity, not just the ones that are not special-cased
  local who
  for who in root all someagent; do
    assert_eq "$(CEL_INBOX_ME=$who _cel_inbox read --for "$who" --workspace ghost-ws --json 2>/dev/null | jq -r '.state' || true)" "no_workspace"
  done
  rm -rf "$CEL_INBOX_DIR" "$REG"
}

# THE SAME CLASS OF ANSWER EXITS THE SAME WAY. "standing here names no
# workspace" and "--workspace names one nothing knows" are one fault - the
# question could not be asked - so both exit 2.
test_inbox_a_workspace_that_does_not_exist_exits_non_zero_either_way() {
  _inbox_registry_fixture
  local d rc=0; d="$(mktemp -d)"
  ( cd "$d" && CEL_INBOX_ME=root _cel_inbox read ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "2"
  rc=0; ( cd "$d" && CEL_INBOX_ME=root _cel_inbox count ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "2"
  rc=0; CEL_INBOX_ME=root _cel_inbox read --for root --workspace ghost-ws >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "2"
  rc=0; CEL_INBOX_ME=root _cel_inbox count --for root --workspace ghost-ws >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "2"
  # a real workspace with nothing unread is still a successful, empty answer
  ( CEL_INBOX_ME=t _cel_inbox send root "read me" --workspace alpha ) >/dev/null 2>&1
  CEL_INBOX_ME=root _cel_inbox read --for root --workspace alpha >/dev/null 2>&1
  rc=0; CEL_INBOX_ME=root _cel_inbox read --for root --workspace alpha >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0"
  rc=0; CEL_INBOX_ME=root _cel_inbox count --for root --workspace alpha >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0"
  # and the count still puts a number on stdout for the steward's arithmetic
  assert_eq "$(CEL_INBOX_ME=root _cel_inbox count --for root --workspace ghost-ws 2>/dev/null || true)" "0"
  rm -rf "$d" "$CEL_INBOX_DIR" "$REG"
}

# A fingerprint rolls up whatever the kind, `status` included.
test_a_fingerprint_rolls_up_a_status_item_too() {
  _inbox_sandbox
  local a b
  a="$(_cel_inbox send root "afk expired" --from steward --kind status --fp afk-expired --workspace demo 2>/dev/null)"
  b="$(_cel_inbox send root "afk expired" --from steward --kind status --fp afk-expired --workspace demo 2>/dev/null)"
  assert_eq "$b" "$a"
  assert_eq "$(rt_mail_filed demo | jq -s '[.[] | select(.kind == "update" and .ref == "'"$a"'")] | length')" "1"
  rm -rf "$CEL_INBOX_DIR"
}

# ONE OPEN ITEM PER CONDITION, EVEN UNDER CONCURRENCY. The lookup for the open
# item and the append that follows it hold one mailbox lock, so senders of the
# same fingerprint released at the same moment roll up into one item.
test_concurrent_sends_of_one_fingerprint_open_one_item() {
  _inbox_sandbox; export CEL_INBOX_DIR
  local i gate="$CEL_INBOX_DIR/gate" g
  exec {g}>"$gate"; flock -x "$g"
  for i in 1 2 3 4 5 6 7 8; do
    ( exec {g}>&-; flock -s "$gate" true
      _cel_inbox send root "credit is dry ($i)" --from steward --kind blocked --fp quota-dry --workspace demo ) >/dev/null 2>&1 &
  done
  sleep 0.5; exec {g}>&-
  wait
  assert_eq "$(rt_mail_filed demo | jq -s '[.[] | select(.fp == "quota-dry" and .kind == "blocked")] | length')" "1"
  assert_eq "$(rt_mail_filed demo | jq -s '[.[] | select(.kind == "update")] | length')" "7"
  rm -rf "$CEL_INBOX_DIR"
}

# ONE WATCH IS ONE SMALL PROCESS GROUP, NOT A TREE PER WORKSPACE: a single
# merged tail stays bounded however many workspaces are registered.
_inbox_watch_bg() { # <parent-pid> <outfile> -> prints the watcher's pgid
  CEL_INBOX_ME=monitor CEL_INBOX_NOTIFY=0 CEL_WATCH_PARENT_POLL=1 \
    setsid "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces --parent "$1" > "$2" 2>/dev/null &
  printf '%s' "$!"
}
_inbox_group_size() { ps -o pid= -g "$1" 2>/dev/null | grep -c . || true; }
# Returns once the watcher of that group listens for mail, which it does after it has taken its place; fails after 20 s.
_inbox_listens() { # <pgid>
  local i p
  for i in {1..200}; do
    for p in $(ps -o pid= -g "$1" 2>/dev/null); do
      ls -l "/proc/$p/fd" 2>/dev/null | grep inotify >/dev/null && return 0
    done
    sleep 0.1
  done
  echo "the watcher never listened"; return 1
}

test_inbox_watch_all_workspaces_is_a_bounded_process_group() {
  _inbox_registry_fixture
  mkdir -p "$REG/gamma" "$REG/delta"
  printf '  gamma:\n    path: %s\n  delta:\n    path: %s\n' "$REG/gamma" "$REG/delta" >> "$CEL_REGISTRY"
  sleep 60 & local parent=$!
  local out; out="$(mktemp)"
  local g; g="$(_inbox_watch_bg "$parent" "$out")"
  sleep 1.5
  local n; n="$(_inbox_group_size "$g")"
  [ "$n" -ge 1 ] && [ "$n" -le 6 ] || { echo "watch group has $n processes for 4 workspaces"; kill -- "-$g" "$parent" 2>/dev/null; return 1; }
  ( CEL_INBOX_ME=t _cel_inbox send root "delta news" --workspace delta ) >/dev/null 2>&1
  sleep 1.5
  assert_contains "$(cat "$out")" "[delta] INBOX"
  kill -- "-$g" "$parent" 2>/dev/null
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR" "$REG"
}

# A second watch for the same parent and reader is a duplicate, refused by a
# lock rather than by convention, and the first keeps running.
test_inbox_watch_is_single_per_parent_and_reader() {
  _inbox_registry_fixture
  export XDG_RUNTIME_DIR; XDG_RUNTIME_DIR="$(mktemp -d)"
  sleep 60 & local parent=$!
  local o1 o2; o1="$(mktemp)"; o2="$(mktemp)"
  local g1; g1="$(_inbox_watch_bg "$parent" "$o1")"
  _inbox_listens "$g1" || return 1
  local g2; g2="$(_inbox_watch_bg "$parent" "$o2")"
  sleep 2.5
  assert_eq "$(_inbox_group_size "$g2")" "0"
  [ "$(_inbox_group_size "$g1")" -ge 1 ] || { echo "first watcher died"; return 1; }
  kill -- "-$g1" "$parent" 2>/dev/null
  rm -f "$o1" "$o2"; rm -rf "$CEL_INBOX_DIR" "$REG" "$XDG_RUNTIME_DIR"
}

# The watcher goes when its parent goes - the whole group, not just the top.
test_inbox_watch_group_exits_when_its_parent_dies() {
  _inbox_registry_fixture
  sleep 60 & local parent=$!
  local out; out="$(mktemp)"
  local g; g="$(_inbox_watch_bg "$parent" "$out")"
  sleep 1
  kill "$parent"; wait "$parent" 2>/dev/null || true
  local i; for i in 1 2 3 4 5 6; do [ "$(_inbox_group_size "$g")" = 0 ] && break; sleep 0.5; done
  assert_eq "$(_inbox_group_size "$g")" "0"
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR" "$REG"
}

# --all-workspaces over exactly one mailbox - tail prints no
# `==>` header for a single file - still names the workspace.
test_inbox_watch_all_workspaces_with_one_workspace_names_it() {
  _inbox_sandbox; export CEL_INBOX_DIR
  REG="$(mktemp -d)"; export CEL_REGISTRY="$REG/registry.yaml"
  mkdir -p "$REG/alpha"; printf 'workspaces:\n  alpha:\n    path: %s\n' "$REG/alpha" > "$CEL_REGISTRY"
  local out P pid got; out="$(mktemp)"; P="$(mktemp -d)"
  CEL_PROC_DIR="$P" CEL_INBOX_ME=monitor CEL_INBOX_NOTIFY=0 timeout 5 "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces > "$out" 2>/dev/null &
  pid=$!
  sleep 1.5
  ( CEL_INBOX_ME=t _cel_inbox send root "solo" --workspace alpha ) >/dev/null 2>&1
  sleep 2
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  got="$(cat "$out")"
  rm -f "$out"; rm -rf "$P" "$CEL_INBOX_DIR" "$REG"
  assert_contains "$got" "[alpha] INBOX"
}

# A worker launched with CEL_INBOX_WS but standing outside every workspace
# sends to that workspace, not `default`.
test_inbox_send_outside_any_workspace_honours_cel_inbox_ws() {
  _inbox_sandbox
  local d; d="$(mktemp -d)"
  ( cd "$d" && CEL_INBOX_WS=xenon _cel_inbox send xenon-orch "report" --from w1:p1 >/dev/null 2>&1 )
  assert_contains "$(rt_mail_filed xenon 2>/dev/null)" "report"
  [ ! -e "$CEL_INBOX_DIR/default.jsonl" ] || { echo "sent to default"; return 1; }
  # an explicit --workspace still wins over the launch
  ( cd "$d" && CEL_INBOX_WS=xenon _cel_inbox send xenon-orch "elsewhere" --from w1:p1 --workspace argon >/dev/null 2>&1 )
  assert_contains "$(rt_mail_filed argon 2>/dev/null)" "elsewhere"
  ! { rt_mail_filed xenon | grep -q elsewhere; } || { echo "--workspace lost to CEL_INBOX_WS"; return 1; }
  rm -rf "$CEL_INBOX_DIR" "$d"
}

# A LEFTOVER CEL_INBOX_DIR IS REFUSED, NOT OBEYED. An agent's shell kept a
# test probe's CEL_INBOX_DIR, and its later `cel inbox send` said "queued"
# while writing a scratch mailbox nobody reads. Outside this checkout's test
# suite send, read and count refuse an inbox dir that is not this box's own,
# naming where it points and how to clear it - bash and Rust alike, and
# whatever CEL_SUITE_FENCE says: these commands run detached from the runner
# (tests/lib/outside-suite.sh) with the suite's fence still exported, as a
# script that sets it would. The real inbox spelt another way is fine, and
# inside the suite a test's own mailbox stands. (This test's own
# XDG_DATA_HOME stands in for the box's: its cel/inbox is the real inbox.)
test_inbox_refuses_a_leftover_inbox_dir_outside_the_suite() {
  local T out v; T="$(mktemp -d)"
  local real="$XDG_DATA_HOME/cel/inbox" scratch="$T/scratch"
  mkdir -p "$real" "$scratch"
  [ -n "${CEL_SUITE_FENCE:-}" ] || { echo "the suite's fence is not exported"; rm -rf "$T"; return 1; }
  for v in "send root review-me --kind blocked --from w1:p1 --workspace demo" \
           "read --for root --workspace demo" "count --for root --workspace demo"; do
    # shellcheck disable=SC2086 # each is its argv
    run_outside_suite "$T/out" env CEL_INBOX_DIR="$scratch" "$CEL_ROOT/bin/cel" inbox $v || { rm -rf "$T"; return 1; }
    out="$(cat "$T/out")"
    assert_eq "$(cat "$T/out.rc")" 1 || { echo "cel inbox $v: $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "cel inbox ${v%% *}: CEL_INBOX_DIR points at $scratch, not this box's inbox ($real)" || { rm -rf "$T"; return 1; }
    assert_contains "$out" "unset CEL_INBOX_DIR" || { rm -rf "$T"; return 1; }
  done
  # the library path every other library sends, files and counts by (cmd_inbox) refuses it too
  for v in "cmd_inbox send root review-me --from w1:p1 --workspace demo" \
           "printf '{\"id\":\"1\"}\n' | cmd_inbox append --workspace demo" "cmd_inbox count --for root --workspace demo"; do
    run_outside_suite "$T/out" env CEL_INBOX_DIR="$scratch" bash -c '. "$CEL_ROOT/lib/rt.sh"; '"$v" || { rm -rf "$T"; return 1; }
    out="$(cat "$T/out")"
    assert_eq "$(cat "$T/out.rc")" 1 || { echo "$v: $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "CEL_INBOX_DIR points at $scratch, not this box's inbox ($real)" || { rm -rf "$T"; return 1; }
  done
  [ -z "$(ls -A "$scratch")" ] || { echo "the scratch mailbox was written: $(ls -A "$scratch")"; rm -rf "$T"; return 1; }
  # the real inbox, however it is spelt, is not refused
  run_outside_suite "$T/out" env CEL_INBOX_DIR="$XDG_DATA_HOME/cel/../cel/inbox/" \
    "$CEL_ROOT/bin/cel" inbox send root "real" --kind blocked --from w1:p1 --workspace leftover-dir || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/out.rc")" 0 || { echo "the real inbox was refused: $(cat "$T/out")"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$real/leftover-dir.jsonl")" '"message":"real"' || { rm -f "$real/leftover-dir.jsonl"; rm -rf "$T"; return 1; }
  rm -f "$real/leftover-dir.jsonl"
  # inside the suite a test's own mailbox stands
  CEL_INBOX_DIR="$scratch" "$CEL_ROOT/bin/cel" inbox send root "scratch" --kind blocked --from w1:p1 --workspace demo >/dev/null 2>&1 \
    || { echo "the suite's own mailbox was refused"; rm -rf "$T"; return 1; }
  assert_eq "$(CEL_INBOX_DIR="$scratch" "$CEL_ROOT/bin/cel" inbox count --for root --workspace demo 2>/dev/null)" 1 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- the verbs a script reads and files through ------------------------------
# A bash library (cel decide, the steward's sweeps, cel fleet, the risk
# checkpoint) has no mailbox code of its own: it files a record it formed
# with `append`, finds a file with `path`, asks a recipient's counts with
# `mail` and finds the items of one condition with `open --fp`.

# APPEND files the caller's records exactly as given - a question and the
# resolution of the one it supersedes land in one write - after whatever is
# there, under the mailbox lock every writer takes; a line that is not a JSON
# object, no line, or no workspace is refused and nothing is written.
test_inbox_append_files_records_exactly_as_given_under_the_lock() {
  _inbox_sandbox
  local q r out rc
  _cel_inbox send root "first" --workspace demo >/dev/null 2>&1
  q='{"id":"1999999999000000001","ts":"2026-01-01T00:00:00+00:00","to":"owner","kind":"decision","message":"a \"quoted\" question, caf\u00e9 \u2192 bar"}'
  r='{"ref":"1999999999000000001","id":"1999999999000000002","kind":"resolution","to":"owner","message":"withdrawn"}'
  { rt_mail_filed demo; printf '%s\n%s\n' "$q" "$r"; } > "$CEL_INBOX_DIR/want"
  printf '%s\n%s\n' "$q" "$r" | _cel_inbox append --workspace demo || { echo "append failed"; return 1; }
  rt_mail_filed demo | cmp -s "$CEL_INBOX_DIR/want" - || { echo "append changed the records' bytes"; rt_mail_filed demo | diff "$CEL_INBOX_DIR/want" -; return 1; }
  rc=0; out="$(printf '%s\nnot json\n' "$q" | _cel_inbox append --workspace demo 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "line 2 is not a JSON object - nothing was written" || return 1
  rc=0; out="$(: | _cel_inbox append --workspace demo 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "no record on stdin" || return 1
  rc=0; out="$(printf '%s\n' "$q" | _cel_inbox append 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "--workspace is required" || return 1
  rt_mail_filed demo | cmp -s "$CEL_INBOX_DIR/want" - || { echo "a refused append wrote"; return 1; }
  # it waits for the mailbox lock, and lands once the holder lets go: a live holder (as _resolve_race)
  _hold_mail demo || return 1
  ( printf '%s\n' '{"id":"1999999999000000003","to":"owner","kind":"confirm"}' | _cel_inbox append --workspace demo ) & local w=$!
  if [ -e "$CEL_INBOX_DIR/demo.db" ]; then sleep 1; kill -0 "$w" 2>/dev/null || { echo "append did not wait for the store's lock"; kill "$HELD"; return 1; }
  else
    local i; for i in $(seq 50); do [ "$(_inbox_lock_waiters "$CEL_INBOX_DIR/demo.jsonl")" -ge 1 ] && break; sleep 0.1; done
    [ "$(_inbox_lock_waiters "$CEL_INBOX_DIR/demo.jsonl")" -ge 1 ] || { echo "append did not wait for the lock"; kill "$HELD" "$w"; return 1; }
  fi
  rt_mail_filed demo | cmp -s "$CEL_INBOX_DIR/want" - || { echo "append wrote past a held lock"; kill "$HELD" "$w"; return 1; }
  kill "$HELD"; wait "$HELD" 2>/dev/null || true; wait "$w"
  assert_eq "$(rt_mail_filed demo | tail -n 1)" '{"id":"1999999999000000003","to":"owner","kind":"confirm"}'
  rm -rf "$CEL_INBOX_DIR"
}

# PATH says where a mailbox is - the file of a named workspace or of the one
# this folder stands in, or the inbox folder - and, as JSON, whether this box
# knows the workspace (registered, or already holding mail). Standing nowhere
# names nothing: status 2, said.
test_inbox_path_says_where_a_mailbox_is_and_whether_it_is_known() {
  rt_mail_cannot_switch "pins the mailbox file's own path, which a switched workspace does not have" && return 0
  _inbox_registry_fixture
  local IT out rc; IT="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$IT/"; mkdir -p "$IT/repos/lone"
  assert_eq "$(_cel_inbox path --workspace beta)" "$CEL_INBOX_DIR/beta.jsonl" || return 1
  assert_eq "$(cd "$IT/repos/lone" && _cel_inbox path)" "$CEL_INBOX_DIR/alpha.jsonl" || return 1
  assert_eq "$(_cel_inbox path --dir)" "$CEL_INBOX_DIR" || return 1
  assert_eq "$(_cel_inbox path --workspace alpha --json | jq -c .)" \
    "$(jq -nc --arg d "$CEL_INBOX_DIR" '{workspace: "alpha", mailbox: ($d + "/alpha.jsonl"), dir: $d, known: true}')" || return 1
  assert_eq "$(_cel_inbox path --workspace ghost --json | jq -r .known)" false || return 1
  ( CEL_INBOX_ME=t _cel_inbox send root "unregistered, holding mail" --workspace gamma ) >/dev/null 2>&1
  assert_eq "$(_cel_inbox path --workspace gamma --json | jq -r .known)" true || return 1
  rc=0; out="$(cd "$(mktemp -d)" && _cel_inbox path 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  assert_contains "$out" "standing here names no workspace" || return 1
  rc=0; out="$(_cel_inbox path --dir --workspace alpha 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  rm -rf "$IT" "$CEL_INBOX_DIR" "$REG"
}

# All a look could change of demo: its files, or in the store its mail and every reader's place.
_mail_state() {
  [ -e "$CEL_INBOX_DIR/demo.db" ] || { ( cd "$CEL_INBOX_DIR" && cksum ./* ); return; }
  rt_mail_filed demo | cksum; _cel_inbox cursors --workspace demo --json || kill "$$"
}
# MAIL gives each recipient's counts by the inbox's own rules, in one look:
# unread by its own cursor, count as `cel inbox count` says it to the caller
# (whose own cursor counts too), its open decisions and blockers, how long the
# oldest unread has waited, and who is alive to read it. Counts, never a
# message; no cursor moves; root when nobody is named.
test_inbox_mail_gives_each_recipients_counts_and_never_a_message() {
  _inbox_sandbox
  export _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=core
  _inbox_raw demo 1000000000000000001 "$(date -Is -d '2 hours ago')" w1 escalation "the old escalation"
  ( CEL_INBOX_ME=t _cel_inbox send root "ship or hold?" --kind decision --from w1 --workspace demo ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send widget-orch "for the orchestrator" --from w1 --workspace demo ) >/dev/null 2>&1
  ( CEL_INBOX_ME=t _cel_inbox send all "for everyone" --from w1 --workspace demo ) >/dev/null 2>&1
  CEL_INBOX_ME=monitor _cel_inbox read --for root --workspace demo >/dev/null 2>&1
  local before out; before="$(_mail_state)"
  out="$(CEL_INBOX_ME=monitor _cel_inbox mail --workspace demo --for root --for widget-orch)" || { echo "mail failed"; return 1; }
  assert_eq "$(printf '%s\n' "$out" | jq -c '{for, unread, count, open, reader}')" \
    '{"for":"root","unread":3,"count":0,"open":1,"reader":"core"}
{"for":"widget-orch","unread":2,"count":2,"open":0,"reader":""}' || return 1
  assert_eq "$(CEL_INBOX_ME=monitor _cel_inbox count --for root --workspace demo)" 0 || return 1
  local secs; secs="$(printf '%s\n' "$out" | jq -r 'select(.for == "root") | .oldest_secs')"
  [ "$secs" -ge 7100 ] && [ "$secs" -le 7400 ] || { echo "oldest unread waited $secs s, not two hours"; return 1; }
  ! grep -qE 'escalation"|ship or hold|for the orchestrator|for everyone' <<<"$out" || { echo "mail showed a message"; return 1; }
  assert_eq "$(_mail_state)" "$before" || { echo "a look moved a cursor or wrote"; return 1; }
  assert_eq "$(_cel_inbox mail --workspace demo | jq -r .for)" root || return 1
  rm -rf "$CEL_INBOX_DIR"
}

# OPEN --FP lists every open item of one condition key, oldest first - a
# mailbox written before roll-up can hold several - leaving out what is
# resolved, updates and resolutions; --from and --for narrow it, and with no
# --for it is any reader's. Ids, never a message: an agent may ask, though
# `open` itself still reads only its own mailbox.
test_inbox_open_fp_lists_every_open_item_of_one_condition() {
  _inbox_sandbox
  {
    printf '%s\n' '{"id":"101","to":"root","from":"steward","kind":"blocked","fp":"k","message":"a"}'
    printf '%s\n' '{"id":"102","to":"root","from":"steward","kind":"status","fp":"k","message":"b"}'
    printf '%s\n' '{"id":"103","to":"root","from":"steward","kind":"blocked","fp":"k","message":"c"}'
    printf '%s\n' '{"id":"104","to":"root","kind":"resolution","ref":"103","by":"x","message":"r"}'
    printf '%s\n' '{"id":"105","to":"root","from":"other","kind":"blocked","fp":"k","message":"d"}'
    printf '%s\n' '{"id":"106","to":"widget-orch","from":"steward","kind":"blocked","fp":"k","message":"e"}'
    printf '%s\n' '{"id":"107","to":"root","from":"steward","kind":"update","ref":"101","fp":"k","message":"f"}'
    printf '%s\n' '{"id":"108","to":"root","from":"steward","kind":"blocked","fp":"other","message":"g"}'
  } | "$CEL_ROOT/bin/cel" inbox append --workspace demo || return 1
  local one; one="$(_cel_inbox open --fp k --from steward --for root --workspace demo)" || return 1
  assert_eq "$one" $'101\n102' || return 1
  assert_eq "$(_cel_inbox open --fp k --from steward --workspace demo)" $'101\n102\n106' || return 1
  assert_eq "$(_cel_inbox open --fp k --workspace demo)" $'101\n102\n105\n106' || return 1
  assert_eq "$(_cel_inbox open --fp none --workspace demo)" "" || return 1
  assert_eq "$(_inbox_as widget-orch open --fp k --from steward --for root --workspace demo)" $'101\n102\nrc=0' || return 1
  assert_contains "$(_inbox_as widget-orch open --for root --workspace demo)" "mailbox root is not this agent's (widget-orch)" || return 1
  # An agent looks only at what the steward raised, or what it raised
  # itself: not another sender's conditions, and not every sender's at once.
  assert_contains "$(_inbox_as widget-orch open --fp k --from other --workspace demo)" "an agent (widget-orch) looks only at the open items the steward raised" || return 1
  assert_contains "$(_inbox_as widget-orch open --fp k --workspace demo)" "an agent (widget-orch) looks only at the open items the steward raised" || return 1
  assert_eq "$(_inbox_as widget-orch open --fp k --from widget-orch --workspace demo)" 'rc=0' || return 1
  assert_contains "$(_cel_inbox open --from steward --workspace demo 2>&1)" "--from goes with --fp" || return 1
  assert_contains "$(_cel_inbox open --fp k --json --workspace demo 2>&1)" "not with --ranked, --all-workspaces or --json" || return 1
  rm -rf "$CEL_INBOX_DIR"
}

# THE CLASSIFIER'S KEY IS NOT IN CURL'S ARGV: it reaches curl through a mode-600 header file, removed on return.
test_triage_request_keeps_the_key_out_of_curl_argv() {
  _triage_fixture
  unset CEL_TRIAGE_POST
  local key="sk-or-v1-$(printf 'k%.0s' {1..40})"
  mkdir -p "$TB/bin"
  cat > "$TB/bin/curl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TB/curl.argv"
for a in "\$@"; do case "\$a" in @*) [ "\$a" = "@-" ] || { printf '%s' "\${a#@}" > "$TB/curl.hdrpath"; stat -c %a "\${a#@}" > "$TB/curl.mode"; cat "\${a#@}" > "$TB/curl.hdr"; } ;; esac; done
cat >/dev/null
printf '{"answers":{}}'
EOS
  chmod +x "$TB/bin/curl"
  _triage_send status "LEVEL3 a status message"
  PATH="$TB/bin:$PATH" OPENROUTER_API_KEY="$key" _triage_ranked >/dev/null 2>&1
  [ -s "$TB/curl.argv" ] || { echo "the classifier never called curl"; rm -rf "$TB" "$CEL_INBOX_DIR"; return 1; }
  case "$(cat "$TB/curl.argv")" in *"$key"*) echo "the key is in curl's argv"; rm -rf "$TB" "$CEL_INBOX_DIR"; return 1 ;; esac
  assert_eq "$(cat "$TB/curl.mode")" 600 || { rm -rf "$TB" "$CEL_INBOX_DIR"; return 1; }
  assert_contains "$(cat "$TB/curl.hdr")" "authorization: Bearer $key" || { rm -rf "$TB" "$CEL_INBOX_DIR"; return 1; }
  [ ! -e "$(cat "$TB/curl.hdrpath")" ] || { echo "the header file was left behind"; rm -rf "$TB" "$CEL_INBOX_DIR"; return 1; }
  rm -rf "$TB" "$CEL_INBOX_DIR"
}

# --- b279: a watch whose mailbox cannot be read says so once, when that has lasted CEL_INBOX_TROUBLE_SECS
# (1 s here), keeps trying, and says once that it can be read again, then delivers the mail that came
# meanwhile. Nothing before the trouble is told again.
_trouble_watch_start() { # <out> - a watch for root on demo, its trouble limit in one second
  CEL_INBOX_TROUBLE_SECS=1 CEL_INBOX_WAIT_POLL=0.2 CEL_INBOX_ME=root CEL_INBOX_NOTIFY=0 \
    "$CEL_ROOT/bin/cel" inbox watch --for root --workspace demo > "$1" 2>/dev/null &
  TW=$!
}
test_watch_says_once_when_its_mailbox_cannot_be_read_and_again_when_it_can() {
  rt_mail_cannot_switch "chmods the mailbox file itself" && return 0
  _inbox_sandbox
  local out bad=""; out="$(mktemp)"
  _trouble_watch_start "$out"
  sleep 0.5; _cel_inbox send root "first" --from w1:p1 --workspace demo >/dev/null 2>&1
  sleep 1; chmod 000 "$CEL_INBOX_DIR/demo.jsonl"
  sleep 3
  [ "$(grep -c 'cannot be read' "$out")" = 1 ] || bad="want one trouble line: $(cat "$out")"
  grep -q 'cannot be read.*demo.jsonl' "$out" || bad="${bad:-the trouble line names the file: $(cat "$out")}"
  chmod 644 "$CEL_INBOX_DIR/demo.jsonl"; sleep 1
  _cel_inbox send root "meanwhile" --from w1:p1 --workspace demo >/dev/null 2>&1
  sleep 1.5
  kill "$TW" 2>/dev/null; wait "$TW" 2>/dev/null || true
  [ "$(grep -c 'can be read again' "$out")" = 1 ] || bad="${bad:-want one again line: $(cat "$out")}"
  [ "$(grep -c 'INBOX.*meanwhile' "$out")" = 1 ] || bad="${bad:-the mail that came meanwhile, once: $(cat "$out")}"
  [ "$(grep -c 'INBOX.*first' "$out")" = 1 ] || bad="${bad:-nothing old told again: $(cat "$out")}"
  [ "$(grep -n 'can be read again' "$out" | cut -d: -f1)" -lt "$(grep -n 'INBOX.*meanwhile' "$out" | cut -d: -f1)" ] || bad="${bad:-the again line comes before the mail: $(cat "$out")}"
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A trouble shorter than the limit is not said: the watch is silent through a fault that is cleared in time.
test_watch_says_nothing_for_a_trouble_cleared_within_its_limit() {
  rt_mail_cannot_switch "chmods the mailbox file itself" && return 0
  _inbox_sandbox
  local out; out="$(mktemp)"
  CEL_INBOX_TROUBLE_SECS=3 CEL_INBOX_WAIT_POLL=0.2 CEL_INBOX_ME=root CEL_INBOX_NOTIFY=0 \
    "$CEL_ROOT/bin/cel" inbox watch --for root --workspace demo > "$out" 2>/dev/null &
  local w=$!
  sleep 0.5; _cel_inbox send root "first" --from w1:p1 --workspace demo >/dev/null 2>&1
  sleep 0.5; chmod 000 "$CEL_INBOX_DIR/demo.jsonl"
  sleep 1; chmod 644 "$CEL_INBOX_DIR/demo.jsonl"
  sleep 3
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null || true
  local bad=""
  case "$(cat "$out")" in *"cannot be read"*|*"can be read again"*) bad="said a trouble that cleared in time: $(cat "$out")" ;; esac
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A mailbox that is not there yet is not trouble, whatever the limit.
test_watch_says_nothing_for_a_mailbox_not_there_yet() {
  _inbox_sandbox
  local out; out="$(mktemp)"
  _trouble_watch_start "$out"
  sleep 2.5; kill "$TW" 2>/dev/null; wait "$TW" 2>/dev/null || true
  local bad=""
  case "$(cat "$out")" in *"cannot be read"*) bad="said trouble for a mailbox not there: $(cat "$out")" ;; esac
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A store that is damaged while it keeps the mail: said once, by the store's file, and again when it is back.
test_watch_says_a_damaged_store_once_and_again_when_it_reads() {
  rt_mail_cannot_switch "writes the mailbox file itself, and switches it" && return 0
  _inbox_sandbox
  : > "$CEL_INBOX_DIR/demo.jsonl"
  CEL_ROLE=core CEL_INBOX_DIR="$CEL_INBOX_DIR" "$CEL_ROOT/bin/cel" store switch demo >/dev/null 2>&1 \
    || { echo "could not switch demo"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  local out kept bad=""; out="$(mktemp)"
  _trouble_watch_start "$out"
  sleep 0.5; _cel_inbox send root "stored" --from w1:p1 --workspace demo >/dev/null 2>&1
  sleep 1
  kept="$(mktemp)"; cp "$CEL_INBOX_DIR/demo.db" "$kept"
  rm -f "$CEL_INBOX_DIR/demo.db" "$CEL_INBOX_DIR/demo.db-wal" "$CEL_INBOX_DIR/demo.db-shm"
  printf 'not a database at all, whatever its name says' > "$CEL_INBOX_DIR/demo.db"
  sleep 3
  [ "$(grep -c 'cannot be read' "$out")" = 1 ] || bad="want one trouble line: $(cat "$out")"
  grep -q 'cannot be read.*demo.db' "$out" || bad="${bad:-the trouble line names the store file: $(cat "$out")}"
  cp "$kept" "$CEL_INBOX_DIR/demo.db"; sleep 1
  _cel_inbox send root "back" --from w1:p1 --workspace demo >/dev/null 2>&1
  sleep 1.5
  kill "$TW" 2>/dev/null; wait "$TW" 2>/dev/null || true
  [ "$(grep -c 'can be read again' "$out")" = 1 ] || bad="${bad:-want one again line: $(cat "$out")}"
  [ "$(grep -c 'INBOX.*back' "$out")" = 1 ] || bad="${bad:-the mail that came meanwhile, once: $(cat "$out")}"
  rm -f "$out" "$kept"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# --- b282: a watch of every workspace keeps to the registry while it runs.
_registry_of() { # <ws>... - the registry now lists these, replaced whole as cel does
  local w # a caller keeps its watch's pid in its own w
  { echo 'workspaces:'; for w in "$@"; do mkdir -p "$REG/$w"; printf '  %s:\n    path: %s\n' "$w" "$REG/$w"; done; } > "$REG/next" && mv -f "$REG/next" "$CEL_REGISTRY"
}
_every_watch_start() { # <out> - a watch for root on every workspace, its trouble limit in one second
  EP="$(mktemp -d)"
  CEL_PROC_DIR="$EP" CEL_INBOX_TROUBLE_SECS=1 CEL_INBOX_ME=monitor CEL_INBOX_NOTIFY=0 \
    "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces > "$1" 2>/dev/null &
  EW=$!
}
_every_watch_end() { kill "$EW" 2>/dev/null; wait "$EW" 2>/dev/null || true; rm -rf "$EP" "$REG" "$CEL_INBOX_DIR"; }
_say() { ( CEL_INBOX_ME=t _cel_inbox send root "$2" --workspace "$1" ) >/dev/null 2>&1; }
_told() { grep -c "$2" "$1" || true; } # <out> <pattern>

# A workspace added while the watch runs: its next message is announced, once, and nothing
# from before it was added. On files, and with its mail in a store.
_watch_follows_an_added_workspace() { # <files|store>
  _inbox_registry_fixture
  local out bad=""; out="$(mktemp)"
  _say gamma "before it was added"
  if [ "$1" = store ]; then
    CEL_ROLE=core "$CEL_ROOT/bin/cel" store switch gamma >/dev/null 2>&1 || { echo "could not switch gamma"; rm -rf "$REG" "$CEL_INBOX_DIR"; return 1; }
  fi
  _every_watch_start "$out"
  sleep 1.5; _say alpha "to alpha"; _say gamma "not registered yet"
  sleep 1; _registry_of alpha beta gamma
  sleep 0.2; _say gamma "the first one"
  sleep 1.5; _say gamma "the second one"; _say beta "to beta"
  sleep 1.5; _every_watch_end
  [ "$(_told "$out" '^\[gamma\] INBOX.*the first one')" = 1 ] || bad="the first message to an added workspace, once: $(cat "$out")"
  [ "$(_told "$out" '^\[gamma\] INBOX.*the second one')" = 1 ] || bad="${bad:-the second one, once: $(cat "$out")}"
  [ "$(_told "$out" 'before it was added\|not registered yet')" = 0 ] || bad="${bad:-old mail told as new: $(cat "$out")}"
  [ "$(_told "$out" 'to alpha\|to beta')" = 2 ] || bad="${bad:-the others, once each: $(cat "$out")}"
  rm -f "$out"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}
test_watch_follows_a_workspace_added_while_it_runs() { _watch_follows_an_added_workspace files; }
test_watch_follows_a_workspace_with_a_store_added_while_it_runs() {
  rt_mail_cannot_switch "switches the mailbox itself" && return 0
  _watch_follows_an_added_workspace store
}

# A workspace removed is let go without a word, though its mailbox had been said unreadable
# and is then deleted; one added again is followed again, from then on.
test_watch_lets_go_of_a_workspace_removed_while_it_runs() {
  rt_mail_cannot_switch "chmods the mailbox file itself" && return 0
  _inbox_registry_fixture
  local out bad=""; out="$(mktemp)"
  _say beta "old"
  _every_watch_start "$out"
  sleep 1.5; chmod 000 "$CEL_INBOX_DIR/beta.jsonl"; _say alpha "wake"
  sleep 2.5
  [ "$(_told "$out" 'the mailbox of beta cannot be read')" = 1 ] || bad="want one trouble line: $(cat "$out")"
  _registry_of alpha; rm -f "$CEL_INBOX_DIR/beta.jsonl"
  sleep 1.5; _say beta "to a removed workspace"; _say alpha "still here"
  sleep 1.5; _registry_of alpha beta
  sleep 0.2; _say beta "added again"
  sleep 1.5; _every_watch_end
  [ "$(_told "$out" 'the mailbox of beta')" = 1 ] || bad="${bad:-a word on a removed workspace: $(cat "$out")}"
  [ "$(_told "$out" 'to a removed workspace')" = 0 ] || bad="${bad:-a removed workspace is still followed: $(cat "$out")}"
  [ "$(_told "$out" 'still here')" = 1 ] || bad="${bad:-the other one is lost: $(cat "$out")}"
  [ "$(_told "$out" '^\[beta\] INBOX.*added again')" = 1 ] || bad="${bad:-one added again: $(cat "$out")}"
  rm -f "$out"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A mailbox that was said unreadable and is then deleted is gone, not readable: a watch and
# a wait say so. Mail sent to it later is announced.
test_a_deleted_mailbox_is_never_called_readable() {
  rt_mail_cannot_switch "chmods the mailbox file itself" && return 0
  _inbox_sandbox
  local out bad=""; out="$(mktemp)"
  _cel_inbox send widget-b "seed" --from w1:p1 --workspace demo >/dev/null 2>&1
  _trouble_watch_start "$out"
  sleep 0.5; chmod 000 "$CEL_INBOX_DIR/demo.jsonl"
  _trouble_wait_run "$out.wait" 1 60
  [ "$WRC" = 4 ] || bad="the wait did not tell the trouble: rc $WRC $(cat "$out.wait")"
  sleep 1.5; rm -f "$CEL_INBOX_DIR/demo.jsonl"
  _trouble_wait_run "$out.wait" 1 60
  [ "$WRC" = 0 ] || bad="${bad:-the next wait: rc $WRC $(cat "$out.wait")}"
  sleep 1; _cel_inbox send root "a new mailbox" --from w1:p1 --workspace demo >/dev/null 2>&1
  sleep 1.5; kill "$TW" 2>/dev/null; wait "$TW" 2>/dev/null || true
  grep -q 'the mailbox of demo is gone' "$out" || bad="${bad:-the watch: $(cat "$out")}"
  grep -q 'the mailbox of demo is gone' "$out.wait" || bad="${bad:-the wait: $(cat "$out.wait")}"
  [ "$(cat "$out" "$out.wait" | grep -c 'can be read again')" = 0 ] || bad="${bad:-a deleted mailbox called readable: $(cat "$out" "$out.wait")}"
  [ "$(_told "$out" 'INBOX.*a new mailbox')" = 1 ] || bad="${bad:-the mail sent after: $(cat "$out")}"
  rm -f "$out" "$out.wait"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# `cel inbox open` with nothing open says so - on stderr, for the Stop hook counts its lines -
# and never of a mailbox it could not read.
test_open_says_nothing_is_open_and_never_of_a_mailbox_it_cannot_read() {
  _inbox_registry_fixture
  local d; d="$(mktemp -d)"
  _cel_inbox send root "a status, not a decision" --from w1:p1 --workspace alpha >/dev/null 2>&1
  _cel_inbox open --for root --workspace alpha > "$d/out" 2> "$d/err" || { echo "open failed: $(cat "$d/err")"; return 1; }
  [ ! -s "$d/out" ] || { echo "a line the Stop hook would count: $(cat "$d/out")"; return 1; }
  assert_contains "$(cat "$d/err")" "root: nothing open in alpha" || return 1
  _cel_inbox open --for root --all-workspaces > "$d/out" 2> "$d/err" || return 1
  [ ! -s "$d/out" ] || { echo "a line counted: $(cat "$d/out")"; return 1; }
  assert_contains "$(cat "$d/err")" "root: nothing open in any registered workspace" || return 1
  _cel_inbox open --for root --json --workspace alpha > "$d/out" 2> "$d/err" || return 1
  [ ! -s "$d/out" ] && [ ! -s "$d/err" ] || { echo "--json said something: $(cat "$d/out" "$d/err")"; return 1; }
  _cel_inbox send root "one to decide" --kind decision --from w1:p1 --workspace alpha >/dev/null 2>&1
  _cel_inbox open --for root --all-workspaces > "$d/out" 2> "$d/err" || return 1
  assert_eq "$(grep -c 'one to decide' "$d/out")" 1 || return 1
  ! grep -q 'nothing open' "$d/err" || { echo "nothing open beside an open item"; return 1; }
  rt_mail_cannot_switch "chmods the mailbox file itself" && return 0
  chmod 000 "$CEL_INBOX_DIR/alpha.jsonl"
  _cel_inbox open --for root --workspace alpha > "$d/out" 2> "$d/err" && { echo "open of a mailbox it cannot read exited 0"; return 1; }
  assert_contains "$(cat "$d/err")" "alpha.jsonl" || return 1
  _cel_inbox open --for root --all-workspaces > "$d/out" 2> "$d/err" && { echo "open of every workspace hid the one it cannot read"; return 1; }
  ! grep -q 'nothing open' "$d/err" || { echo "nothing open, of a mailbox nobody could read"; return 1; }
}

# With a registry that cannot be read nobody knows which workspaces there are: a look at every
# one of them fails and names the registry, and says neither "nothing open" nor "no unread mail".
test_a_look_at_every_workspace_fails_when_the_registry_cannot_be_read() {
  _inbox_registry_fixture
  local d verb; d="$(mktemp -d)"
  : > "$CEL_REGISTRY"
  for verb in open read; do
    _cel_inbox "$verb" --for root --all-workspaces > "$d/out" 2> "$d/err" && { echo "$verb exited 0: $(cat "$d/err")"; return 1; }
    assert_contains "$(cat "$d/err")" "$CEL_REGISTRY is not there or cannot be read" || return 1
    ! grep -qi 'nothing open\|no unread' "$d/err" || { echo "$verb: $(cat "$d/err")"; return 1; }
  done
  printf 'workspaces: {}\n' > "$CEL_REGISTRY"
  for verb in open read; do
    _cel_inbox "$verb" --for root --all-workspaces > "$d/out" 2> "$d/err" || { echo "$verb failed on a registry with no workspace: $(cat "$d/err")"; return 1; }
  done
}

# A registry that cannot be read changes nothing: the watch keeps what it follows, and takes
# up the change once it can be read - with the mail sent from the change on.
test_watch_keeps_what_it_follows_while_the_registry_cannot_be_read() {
  _inbox_registry_fixture
  local out bad=""; out="$(mktemp)"
  _every_watch_start "$out"
  sleep 1.5; printf 'workspaces: [not, a, registry\n' > "$CEL_REGISTRY"
  sleep 0.2; _say alpha "with a torn registry"; _say gamma "sent before the mend"
  sleep 1; rm -f "$CEL_REGISTRY"; _say beta "with none"
  sleep 1; _registry_of alpha beta gamma
  # nothing more is sent: the watch comes back to the registry by itself
  sleep 5; _say gamma "after"
  sleep 1.5; _every_watch_end
  [ "$(_told "$out" 'with a torn registry\|with none')" = 2 ] || bad="it let go of what it followed: $(cat "$out")"
  [ "$(_told "$out" 'sent before the mend')" = 1 ] || bad="${bad:-mail sent since the change, once: $(cat "$out")}"
  [ "$(_told "$out" '^\[gamma\] INBOX.*after')" = 1 ] || bad="${bad:-the added workspace: $(cat "$out")}"
  rm -f "$out"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A registry cut to nothing (an editor that truncates first, a full disk) has no document: it is
# not one that lists no workspace. The watch keeps what it follows until the file is back.
test_watch_keeps_what_it_follows_while_the_registry_is_an_empty_file() {
  _inbox_registry_fixture
  local out bad=""; out="$(mktemp)"
  _every_watch_start "$out"
  sleep 1.5; : > "$CEL_REGISTRY"
  sleep 0.2; _say alpha "with an empty registry"; _say beta "with an empty registry"
  sleep 1.5; printf '# only a comment\n' > "$CEL_REGISTRY"
  sleep 0.2; _say alpha "with a comment for a registry"
  sleep 1.5; _registry_of alpha beta
  sleep 5; _say beta "after the mend"
  sleep 1.5; _every_watch_end
  [ "$(_told "$out" 'with an empty registry')" = 2 ] || bad="it let go of what it followed: $(cat "$out")"
  [ "$(_told "$out" 'with a comment for a registry')" = 1 ] || bad="${bad:-a registry with no document was read as an empty one: $(cat "$out")}"
  [ "$(_told "$out" 'after the mend')" = 1 ] || bad="${bad:-after the mend: $(cat "$out")}"
  rm -f "$out"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# --- b306: a watch of every workspace that starts without the list says so once, on its line; it
# follows every workspace once the list reads, and the mail sent meanwhile is announced once. On files,
# and with the mail in a store.
_list_unreadable() { printf 'workspaces: [not, a, registry\n' > "$CEL_REGISTRY"; }
_list_without_the_list() { # <files|store>
  _inbox_registry_fixture
  _list_unreadable
  _say beta "sent before the watch"
  if [ "$1" = store ]; then
    CEL_ROLE=core "$CEL_ROOT/bin/cel" store switch beta >/dev/null 2>&1 || { echo "could not switch beta"; rm -rf "$REG" "$CEL_INBOX_DIR"; return 1; }
  fi
  local out bad=""; out="$(mktemp)"
  _every_watch_start "$out"
  sleep 0.5; _say beta "sent while the list cannot be read"; _say alpha "to alpha while the list cannot be read"
  sleep 1.5
  [ "$(_told "$out" 'the list of workspaces cannot be read')" = 1 ] || bad="want one line that the list cannot be read: $(cat "$out")"
  grep -q "the list of workspaces cannot be read: $CEL_REGISTRY: " "$out" || bad="${bad:-the line names the registry file and the reason: $(cat "$out")}"
  _registry_of alpha beta
  sleep 4
  _say alpha "to alpha after the list reads"; _say beta "to beta after the list reads"
  sleep 1.5; _every_watch_end
  [ "$(_told "$out" 'can be read again')" = 1 ] || bad="${bad:-want one line that the list can be read again: $(cat "$out")}"
  [ "$(_told "$out" '^\[beta\] INBOX.*sent while the list cannot be read')" = 1 ] || bad="${bad:-the mail sent meanwhile to beta, once: $(cat "$out")}"
  [ "$(_told "$out" '^\[alpha\] INBOX.*to alpha while the list cannot be read')" = 1 ] || bad="${bad:-the mail sent meanwhile to alpha, once: $(cat "$out")}"
  [ "$(_told "$out" 'sent before the watch')" = 0 ] || bad="${bad:-mail from before the watch told as new: $(cat "$out")}"
  [ "$(_told "$out" 'after the list reads')" = 2 ] || bad="${bad:-the mail after the list reads, once each: $(cat "$out")}"
  [ "$(grep -n 'can be read again' "$out" | cut -d: -f1)" -lt "$(grep -n 'INBOX.*while the list' "$out" | head -1 | cut -d: -f1)" ] || bad="${bad:-the again line comes before the mail it follows: $(cat "$out")}"
  rm -f "$out"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}
test_every_watch_that_starts_without_the_list_says_so_once_and_follows_every_workspace_on_files() {
  _list_without_the_list files
}
test_every_watch_that_starts_without_the_list_says_so_once_and_follows_every_workspace_in_a_store() {
  rt_mail_cannot_switch "switches the mailbox itself" && return 0
  _list_without_the_list store
}

# A watch started by a hook begins when its process started: the hook has counted the mail by then. The mail that
# lands while the watch still waits for its lock, on a list that cannot be read, is told once the list reads.
test_every_watch_without_the_list_tells_the_mail_that_landed_while_it_waited_for_its_lock() {
  _inbox_registry_fixture
  export XDG_RUNTIME_DIR; XDG_RUNTIME_DIR="$(mktemp -d)"
  _list_unreadable
  _say beta "sent before the watch"
  sleep 0.5
  sleep 300 & local p=$!
  local out bad="" lock held w; out="$(mktemp)"
  lock="$XDG_RUNTIME_DIR/cel-inbox-watch/root.$p.lock"; mkdir -p "${lock%/*}"
  exec {held}>>"$lock"; flock "$held"
  CEL_INBOX_WATCH_LOCK_WAIT=10 CEL_INBOX_ME=monitor CEL_INBOX_NOTIFY=0 \
    "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces --parent "$p" > "$out" 2>/dev/null {held}>&- &
  w=$!
  sleep 1; _say beta "sent while it waited for its lock"
  sleep 1; exec {held}>&-
  sleep 1.5; _registry_of alpha beta
  sleep 4
  kill "$w" "$p" 2>/dev/null || true; wait "$w" "$p" 2>/dev/null || true
  [ "$(_told "$out" 'INBOX.*sent while it waited for its lock')" = 1 ] || bad="the mail that landed while the watch waited for its lock, once: $(cat "$out")"
  [ "$(_told "$out" 'sent before the watch')" = 0 ] || bad="${bad:-mail from before the watch told as new: $(cat "$out")}"
  rm -rf "$out" "$XDG_RUNTIME_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A list that reads again before its trouble has lasted the limit is not said at all.
test_every_watch_that_starts_without_the_list_says_nothing_for_a_list_mended_within_its_limit() {
  _inbox_registry_fixture
  _list_unreadable
  local out bad=""; out="$(mktemp)"
  EP="$(mktemp -d)"
  CEL_PROC_DIR="$EP" CEL_INBOX_TROUBLE_SECS=3 CEL_INBOX_ME=monitor CEL_INBOX_NOTIFY=0 \
    "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces > "$out" 2>/dev/null &
  EW=$!
  sleep 1.5; _registry_of alpha beta
  sleep 3; _every_watch_end
  case "$(cat "$out")" in *"cannot be read"*|*"can be read again"*) bad="said a trouble mended within its limit: $(cat "$out")" ;; esac
  rm -f "$out"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# A watch of every workspace says in its lock what it follows (`follows`, then one workspace a line), so
# that doctor can judge it without a guess.
test_every_watch_says_in_its_lock_what_it_follows() {
  _inbox_registry_fixture
  export XDG_RUNTIME_DIR; XDG_RUNTIME_DIR="$(mktemp -d)"
  sleep 300 & local p=$!
  local out bad="" lock w
  out="$(mktemp)"
  CEL_INBOX_ME=monitor CEL_INBOX_NOTIFY=0 "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces --parent "$p" > "$out" 2>/dev/null &
  w=$!
  sleep 1
  lock="$XDG_RUNTIME_DIR/cel-inbox-watch/root.$p.lock"
  [ "$(cat "$lock" 2>/dev/null)" = "$(printf 'follows\nalpha\nbeta')" ] || bad="the lock says what the watch follows: $(cat "$lock" 2>/dev/null)"
  # a workspace added: the next mail wakes the watch, which follows it and rewrites the lock - each name once
  _registry_of alpha beta gamma
  _say alpha "wake one"
  sleep 1
  [ "$(cat "$lock" 2>/dev/null)" = "$(printf 'follows\nalpha\nbeta\ngamma')" ] || bad="${bad:-a workspace added is in the lock, once, and nothing of the first record is left: $(cat "$lock" 2>/dev/null)}"
  # a workspace removed: the rewrite is shorter than the record it replaces, so the truncation is what is checked
  _registry_of alpha gamma
  _say gamma "wake two"
  sleep 1
  [ "$(cat "$lock" 2>/dev/null)" = "$(printf 'follows\nalpha\ngamma')" ] || bad="${bad:-a shorter rewrite leaves nothing of the longer one: $(cat "$lock" 2>/dev/null)}"
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null || true
  kill "$p" 2>/dev/null; wait "$p" 2>/dev/null || true
  rm -rf "$XDG_RUNTIME_DIR" "$out" "$REG" "$CEL_INBOX_DIR"; unset XDG_RUNTIME_DIR
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# The wait names one mailbox and reads no list: a list that cannot be read changes nothing for it.
test_a_wait_for_one_mailbox_is_not_affected_by_a_list_that_cannot_be_read() {
  _inbox_registry_fixture
  _list_unreadable
  ( sleep 1; _say alpha "wake up" ) &
  local out rc=0
  out="$(timeout 20 "$CEL_ROOT/bin/cel" inbox wait --for root --workspace alpha 2>&1)" || rc=$?
  wait
  rm -rf "$REG" "$CEL_INBOX_DIR"
  [ "$rc" = 0 ] || { echo "the wait ended $rc: $out"; return 1; }
  case "$out" in *"wake up"*) ;; *) echo "the wait did not deliver its mail: $out"; return 1 ;; esac
  case "$out" in *"cannot be read"*) echo "the wait spoke of the list: $out"; return 1 ;; esac
}

# One wait for root on demo, run to its end (limit <1> secs, max <2> secs); its status in WRC.
_trouble_wait_run() { # <out> <limit> <max>
  # A wait that stops exits 4: its status is kept here, not taken for a failure under set -e.
  WRC=0
  CEL_INBOX_TROUBLE_SECS="$2" CEL_INBOX_WAIT_POLL=0.2 CEL_INBOX_WAIT_MAX="$3" CEL_INBOX_ME=root CEL_INBOX_NOTIFY=0 \
    /usr/bin/timeout 20 "$CEL_ROOT/bin/cel" inbox wait --for root --workspace demo > "$1" 2>/dev/null || WRC=$?
}

# b279 review: a wait counts its trouble afresh after a repair that puts the mailbox's mark back as it was. The first
# blip is repaired (mode and mark as before); a second blip, 1.5 s into a 3 s limit, must not be told at once for the
# first blip's start. Red where the failed look keeps the first start and a healthy look that finds the mark unchanged
# never counts again.
test_wait_counts_its_trouble_afresh_after_a_repair_that_restores_the_mark() {
  rt_mail_cannot_switch "chmods the mailbox file itself" && return 0
  _inbox_sandbox
  _cel_inbox send widget-b "seed" --from w1:p1 --workspace demo >/dev/null 2>&1
  local out bad="" w
  out="$(mktemp)"
  CEL_INBOX_TROUBLE_SECS=3 CEL_INBOX_WAIT_POLL=0.2 CEL_INBOX_WAIT_MAX=60 CEL_INBOX_ME=root CEL_INBOX_NOTIFY=0 \
    "$CEL_ROOT/bin/cel" inbox wait --for root --workspace demo > "$out" 2>/dev/null &
  w=$!
  sleep 0.5; chmod 000 "$CEL_INBOX_DIR/demo.jsonl"
  sleep 1; chmod 644 "$CEL_INBOX_DIR/demo.jsonl"
  sleep 3; chmod 000 "$CEL_INBOX_DIR/demo.jsonl"
  sleep 1.5
  kill -0 "$w" 2>/dev/null || bad="the wait ended on a second trouble that had lasted 1.5 s of its 3 s limit: $(cat "$out")"
  kill "$w" 2>/dev/null || true; wait "$w" 2>/dev/null || true
  chmod 644 "$CEL_INBOX_DIR/demo.jsonl"
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# b279 review: a trouble a wait told ends with that wait. A repair nobody watched, then a new trouble, is told by the
# next wait after its own limit: the record of the first is tied to that trouble, it does not silence the reader.
test_wait_tells_a_new_trouble_after_a_repair_nobody_watched() {
  rt_mail_cannot_switch "chmods the mailbox file itself" && return 0
  _inbox_sandbox
  _cel_inbox send widget-b "seed" --from w1:p1 --workspace demo >/dev/null 2>&1
  local out bad="" WRC
  out="$(mktemp)"
  chmod 000 "$CEL_INBOX_DIR/demo.jsonl"
  _trouble_wait_run "$out" 1 8
  [ "$WRC" = 4 ] && grep -q 'cannot be read' "$out" || bad="the first wait did not tell its trouble (rc $WRC): $(cat "$out")"
  chmod 644 "$CEL_INBOX_DIR/demo.jsonl"; sleep 0.3; chmod 000 "$CEL_INBOX_DIR/demo.jsonl"
  _trouble_wait_run "$out" 1 8
  [ -z "$bad" ] || { rm -f "$out"; rm -rf "$CEL_INBOX_DIR"; echo "$bad"; return 1; }
  [ "$WRC" = 4 ] && grep -q 'cannot be read' "$out" || bad="the next wait kept quiet about a new trouble (rc $WRC): $(cat "$out")"
  chmod 644 "$CEL_INBOX_DIR/demo.jsonl"
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# b279 review: a trouble that is not the mailbox file's (here root's cursor) lasts while others go on sending: new mail in
# the mailbox is no repair, so the next wait is as quiet as it is without it.
test_wait_is_quiet_about_a_told_cursor_fault_while_mail_arrives() {
  rt_mail_cannot_switch "puts a folder in a cursor file's place" && return 0
  _inbox_sandbox
  _cel_inbox send widget-b "seed" --from w1:p1 --workspace demo >/dev/null 2>&1
  local out bad="" WRC
  out="$(mktemp)"
  mkdir "$CEL_INBOX_DIR/demo.root.cursor"
  _trouble_wait_run "$out" 1 8
  [ "$WRC" = 4 ] && grep -q 'cannot be read' "$out" || bad="the first wait did not tell its trouble (rc $WRC): $(cat "$out")"
  _cel_inbox send widget-b "more" --from w1:p1 --workspace demo >/dev/null 2>&1
  _trouble_wait_run "$out" 1 4
  [ "$WRC" = 3 ] && ! grep -q 'cannot be read' "$out" || bad="${bad:-the next wait told the same trouble again for new mail (rc $WRC): $(cat "$out")}"
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# b279: a cursor that cannot be read is named itself, not the mailbox beside it, with what it means for the reader; and the
# line does not say that core is told, since the steward reads mailboxes. The same from a read. A folder in its place, and a
# file its owner may not read (0200: at 000 cel takes it for a file it closed itself, and opens it).
test_wait_and_read_name_the_cursor_that_cannot_be_read() {
  rt_mail_cannot_switch "puts a folder in a cursor file's place" && return 0
  _inbox_sandbox
  _cel_inbox send widget-b "seed" --from w1:p1 --workspace demo >/dev/null 2>&1
  local out bad="" WRC how c="$CEL_INBOX_DIR/demo.root.cursor"
  out="$(mktemp)"
  for how in folder permission; do
    rm -rf "$c"
    case "$how" in
      folder) mkdir "$c" ;;
      permission) [ "$(id -u)" != 0 ] || continue; printf '1\n' > "$c"; chmod 200 "$c" ;;
    esac
    rm -rf "${XDG_STATE_HOME:-$HOME/.local/state}/cel/inbox-trouble"
    _trouble_wait_run "$out" 1 8
    [ "$WRC" = 4 ] || bad="${bad:-$how: the wait did not tell (rc $WRC): $(cat "$out")}"
    CEL_INBOX_ME=root "$CEL_ROOT/bin/cel" inbox read --for root --workspace demo >/dev/null 2>>"$out" && bad="${bad:-$how: the read did not fail}"
    [ "$(grep -c "$c: " "$out")" = 2 ] || bad="${bad:-$how: want the cursor named by the wait and by the read: $(cat "$out")}"
    ! grep -q 'demo.jsonl' "$out" || bad="${bad:-$how: the mailbox file is named: $(cat "$out")}"
    [ "$(grep -c 'may be told again once the file is mended' "$out")" = 2 ] || bad="${bad:-$how: what it means is not said: $(cat "$out")}"
    ! grep -q 'core is told' "$out" || bad="${bad:-$how: the wait says that core is told: $(cat "$out")}"
  done
  rm -rf "$c"; rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# b279 review: a reader that has read its mail knows the trouble is over, so the next one is told, though the mailbox file
# is just as it was at the first.
test_wait_tells_a_new_cursor_fault_after_the_reader_has_read() {
  rt_mail_cannot_switch "puts a folder in a cursor file's place" && return 0
  _inbox_sandbox
  _cel_inbox send widget-b "seed" --from w1:p1 --workspace demo >/dev/null 2>&1
  local out bad="" WRC
  out="$(mktemp)"
  mkdir "$CEL_INBOX_DIR/demo.root.cursor"
  _trouble_wait_run "$out" 1 8
  [ "$WRC" = 4 ] || bad="the first wait did not tell its trouble (rc $WRC): $(cat "$out")"
  rmdir "$CEL_INBOX_DIR/demo.root.cursor"
  CEL_INBOX_ME=root "$CEL_ROOT/bin/cel" inbox read --for root --workspace demo >/dev/null 2>&1 || bad="${bad:-the mended mailbox did not read}"
  rm -f "$CEL_INBOX_DIR/demo.root.cursor"; mkdir "$CEL_INBOX_DIR/demo.root.cursor"
  _trouble_wait_run "$out" 1 8
  [ "$WRC" = 4 ] && grep -q 'cannot be read' "$out" || bad="${bad:-the next wait kept quiet about a new trouble (rc $WRC): $(cat "$out")}"
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# b279 review: the same for a store. Its mailbox file is closed and does not move with a repair of the store, so the store
# file is looked at too.
test_wait_tells_a_new_trouble_of_a_store_after_a_repair_nobody_watched() {
  rt_mail_cannot_switch "writes the mailbox file itself, and switches it" && return 0
  _inbox_sandbox
  : > "$CEL_INBOX_DIR/demo.jsonl"
  CEL_ROLE=core CEL_INBOX_DIR="$CEL_INBOX_DIR" "$CEL_ROOT/bin/cel" store switch demo >/dev/null 2>&1 \
    || { echo "could not switch demo"; rm -rf "$CEL_INBOX_DIR"; return 1; }
  local out bad="" WRC mode
  out="$(mktemp)"; mode="$(stat -c %a "$CEL_INBOX_DIR/demo.db")"
  chmod 000 "$CEL_INBOX_DIR/demo.db"
  _trouble_wait_run "$out" 1 8
  [ "$WRC" = 4 ] && grep -q 'cannot be read' "$out" || bad="the first wait did not tell its trouble (rc $WRC): $(cat "$out")"
  _trouble_wait_run "$out" 1 4
  [ "$WRC" = 3 ] || bad="${bad:-the next wait told the same trouble again (rc $WRC): $(cat "$out")}"
  chmod "$mode" "$CEL_INBOX_DIR/demo.db"; sleep 0.3; chmod 000 "$CEL_INBOX_DIR/demo.db"
  _trouble_wait_run "$out" 1 8
  [ "$WRC" = 4 ] && grep -q 'cannot be read' "$out" || bad="${bad:-the next wait kept quiet about a new trouble (rc $WRC): $(cat "$out")}"
  chmod "$mode" "$CEL_INBOX_DIR/demo.db"
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}

# b279 review: a record a wait keeps of a told trouble ends after a day, whatever the mailbox says: the trouble is
# still the same here (no repair), and the record is made a day and more old; the next wait tells it again.
test_wait_forgets_a_record_of_a_told_trouble_older_than_a_day() {
  rt_mail_cannot_switch "chmods the mailbox file itself" && return 0
  _inbox_sandbox
  _cel_inbox send widget-b "seed" --from w1:p1 --workspace demo >/dev/null 2>&1
  local out bad="" WRC rec fp sd
  out="$(mktemp)"
  chmod 000 "$CEL_INBOX_DIR/demo.jsonl"
  _trouble_wait_run "$out" 1 8
  [ "$WRC" = 4 ] || bad="the first wait did not tell its trouble (rc $WRC): $(cat "$out")"
  sd="${XDG_STATE_HOME:-$HOME/.local/state}/cel/inbox-trouble"
  rec="$(find "$sd" -type f 2>/dev/null | head -1)"
  [ -n "$rec" ] || bad="${bad:-no record of the told trouble was kept under $sd}"
  if [ -n "$rec" ]; then
    # The record's own second field (the mailbox as told) is kept; only its moment is made a day and more old.
    read -r _ rest < "$rec" || true
    printf '%s %s\n' "$(( EPOCHSECONDS - 2 * 86400 ))" "$rest" > "$rec"
  fi
  _trouble_wait_run "$out" 1 8
  [ -z "$bad" ] || { rm -f "$out"; rm -rf "$CEL_INBOX_DIR"; echo "$bad"; return 1; }
  [ "$WRC" = 4 ] && grep -q 'cannot be read' "$out" || bad="a record a day old silenced a trouble that still lasts (rc $WRC): $(cat "$out")"
  chmod 644 "$CEL_INBOX_DIR/demo.jsonl"
  rm -f "$out"; rm -rf "$CEL_INBOX_DIR"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}
