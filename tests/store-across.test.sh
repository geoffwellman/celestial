# shellcheck shell=bash
# EVERY WRITER OF MAIL, ACROSS A SWITCH AND A BACK (b37). `cel store switch <ws>` moves
# a workspace's mail from its files into the store, and `cel store back <ws>` moves it
# back. A writer that meets either in the middle must wait for it, and then write once,
# where the mail then is. Each writer is held to that at the moment it can meet one: the
# switch with the files sealed, the back with the files writable again.
#
# THE MOMENT IS FORCED, NEVER RACED. The verb stops at a step (CEL_STORE_PAUSE), writes
# CEL_STORE_MARK and goes on when CEL_STORE_GO exists (rust/crates/cel-store/src/switch.rs).
# The steps: `sealed` in a switch (the files are 0444 and still in charge, every lock
# held) and `written` in a back (the files are writable and the store is still in charge,
# every lock held). A back is preceded by a switch that is not paused.
#
# Each writer's test: the verb stops at its moment; the writer starts and is still running
# a second later, so it waits; the verb is let on; the writer exits 0 and its stderr names
# no refusal; its effect is in the mailbox once, read through `cel inbox export` (never the
# file); and the files of a sibling workspace, which nothing should touch, did not change.
# The steward's writers run as `cel steward --step <step>` on a fixture box
# (tests/lib/steward-parity.sh). No test here covers the sandbox relay: a sandbox's inbox
# folder is never switched (cel-agent offers no store verb), so there is nothing to hold.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"
rt_fixture_install

# The writers started by the test in hand, by name, and their statuses once waited for.
declare -A RUN=() RC=()
trap '_across_cleanup' EXIT

# One record as the mailbox holds it: <id> <to> <kind> <from> <message> [extra fields, a JSON object].
_across_rec() {
  local x="${6:-}"
  [ -n "$x" ] || x='{}'
  jq -nc --arg id "$1" --arg to "$2" --arg kind "$3" --arg from "$4" --arg m "$5" --argjson x "$x" \
    '{id: $id, ts: "2026-12-20T10:00:00+11:00", to: $to, from: $from, kind: $kind, message: $m} + $x'
}

# A folder of its own for one test (D), with its inbox (I) and a sibling workspace, sib, that no writer names.
_across_box() {
  D="$(mktemp -d)" || return 1
  I="$D/inbox"
  mkdir -p "$I" || return 1
  export CEL_INBOX_DIR="$I"
  _across_rec 1700000000000000901 root status sib "a sibling's mail" > "$I/sib.jsonl"
}

# The sibling's files, as sums: the writers of the other workspace must leave them as they were.
_across_sums() {
  ( cd "$I" && for f in sib*; do [ ! -f "$f" ] || sha256sum "$f"; done ) | sort
}

# How many records of <ws>'s mail, as kept (the store or the files), match a jq condition.
_across_count() { # <ws> <jq condition>
  rt_mail_filed "$1" | jq -c "select($2)" | grep -c . || true
}

# A writer: `cel <args>` run as a person (no launch marker), in the background. Its stdin is
# <name>.in when the test wrote one; its output goes to <name>.out and <name>.err.
_across_start() { # <name> <cel args...>
  local name="$1" in="$D/$1.in"
  shift
  [ -f "$in" ] || in=/dev/null
  "$CEL_ROOT/bin/cel" "$@" <"$in" >"$D/$name.out" 2>"$D/$name.err" &
  RUN[$name]=$!
}

# The writer waits for the moment: it is blocked on a file lock (the verb holds the locks until it is let on), by
# itself or by a process it started (the steward's step runs in one), and it is still running a second later.
# A writer that has not reached the lock yet is given up to ten seconds to get there.
_across_blocked() { # <name>
  local p="${RUN[$1]}" q
  for q in "$p" $(ps -o pid= --ppid "$p" 2>/dev/null); do
    grep -q locks_lock_inode_wait "/proc/$q/wchan" 2>/dev/null && return 0
  done
  return 1
}
_across_waits() { # <name>
  local i p="${RUN[$1]}"
  for i in $(seq 1 200); do
    _across_blocked "$1" && break
    sleep 0.05
  done
  _across_blocked "$1" || return 1
  sleep 1
  kill -0 "$p" 2>/dev/null && ! grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null
}

# The moment. `switch` stops the switch at its sealed step. `back` switches the workspace
# first, unpaused, and stops its back at the written step. Returns once the verb has written
# its mark, held at that step: VERB is its pid, GO the file that lets it on.
_across_moment() { # <switch|back> <ws>
  local verb step i
  case "$1" in
    switch) verb=switch; step=sealed ;;
    back)
      CEL_ROLE=core "$CEL_ROOT/bin/cel" store switch "$2" >/dev/null || return 1
      verb=back; step=written ;;
    *) echo "_across_moment: no moment named $1" >&2; return 1 ;;
  esac
  MARK="$D/mark"
  GO="$D/go"
  rm -f "$MARK" "$GO"
  CEL_ROLE=core CEL_TESTING=1 CEL_STORE_PAUSE="$step" CEL_STORE_MARK="$MARK" CEL_STORE_GO="$GO" \
    "$CEL_ROOT/bin/cel" store "$verb" "$2" >"$D/verb.out" 2>"$D/verb.err" &
  VERB=$!
  for i in $(seq 1 600); do
    [ -s "$MARK" ] && return 0
    sleep 0.05
  done
  echo "the $verb of $2 never reached its $step step: $(cat "$D/verb.err")" >&2
  return 1
}

# Lets the verb on, and waits for it and for every writer. The writers' statuses go to RC;
# the verb's own failure is the return.
_across_release() {
  : > "$GO"
  local rc=0 n w
  wait "$VERB" || rc=$?
  for n in "${!RUN[@]}"; do
    w=0
    wait "${RUN[$n]}" || w=$?
    RC[$n]=$w
  done
  [ "$rc" = 0 ] || { echo "the verb ended with $rc: $(cat "$D/verb.err")"; return 1; }
}

# A writer that waited for the moment: status 0, and its stderr names no refusal.
_across_clean() { # <name>
  assert_eq "${RC[$1]:-missing}" 0 || { echo "$1 said: $(cat "$D/$1.err")"; return 1; }
  case "$(cat "$D/$1.err")" in
    *"Permission denied"*|*"changed hands"*) echo "$1 said: $(cat "$D/$1.err")"; return 1 ;;
  esac
}

# The test's end, pass or fail: a verb still held is let on, the writers are waited for, and
# the folders go (the steward's fixture box with them).
_across_cleanup() {
  [ -z "${GO:-}" ] || : > "$GO" 2>/dev/null || true
  local p
  for p in "${VERB:-}" "${RUN[@]}"; do
    [ -z "$p" ] || wait "$p" 2>/dev/null || true
  done
  [ -z "${D:-}" ] || rm -rf "$D"
  [ -z "${SP_FX:-}" ] || sp_teardown
  return 0
}

# --- send ------------------------------------------------------------------------------
test_send_waits_across_a_switch_and_is_kept_once() { _across_send switch; }
test_send_waits_across_a_back_and_is_kept_once() { _across_send back; }
_across_send() { # <switch|back>
  _across_box || return 1
  _across_rec 1700000000000000001 root status bo "the mailbox before the $1" > "$I/w.jsonl"
  local sib; sib="$(_across_sums)"
  _across_moment "$1" w || return 1
  _across_start send inbox send ana "a send across the $1" --from bo --workspace w
  _across_waits send || { echo "the send did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean send || return 1
  assert_eq "$(_across_count w '.message == "a send across the '"$1"'"')" 1 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

# A send whose condition key is open is an update of that item, not a second item.
test_send_with_an_open_condition_key_across_a_switch_updates_it() { _across_send_fp switch; }
test_send_with_an_open_condition_key_across_a_back_updates_it() { _across_send_fp back; }
_across_send_fp() { # <switch|back>
  _across_box || return 1
  local sib open
  sib="$(_across_sums)"
  "$CEL_ROOT/bin/cel" inbox send root "the same condition, first" --from bo --workspace w --kind blocked --fp cond-w \
    >"$D/open.out" 2>/dev/null || return 1
  open="$(cat "$D/open.out")"
  [ -n "$open" ] || { echo "the first send named no open item"; return 1; }
  _across_moment "$1" w || return 1
  _across_start fp inbox send root "the same condition, again" --from bo --workspace w --kind blocked --fp cond-w
  _across_waits fp || { echo "the send did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean fp || return 1
  assert_eq "$(cat "$D/fp.out")" "$open" || return 1
  assert_eq "$(_across_count w '.kind == "update" and .ref == "'"$open"'"')" 1 || return 1
  assert_eq "$(_across_count w '.fp == "cond-w"')" 1 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

# --- read ------------------------------------------------------------------------------
test_read_across_a_switch_gives_the_unread_once_and_keeps_its_place() { _across_read switch; }
test_read_across_a_back_gives_the_unread_once_and_keeps_its_place() { _across_read back; }
_across_read() { # <switch|back>
  _across_box || return 1
  local sib again
  sib="$(_across_sums)"
  _across_rec 1700000000000000011 ana decision bo "unread one" > "$I/w.jsonl"
  _across_rec 1700000000000000012 ana status bo "unread two" >> "$I/w.jsonl"
  _across_moment "$1" w || return 1
  _across_start read inbox read --for ana --workspace w
  _across_waits read || { echo "the read did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean read || return 1
  assert_eq "$(grep -c 'unread one' "$D/read.out")" 1 || return 1
  assert_eq "$(grep -c 'unread two' "$D/read.out")" 1 || return 1
  # its place is kept: a read after it gives nothing, and mail sent after it is new
  assert_eq "$("$CEL_ROOT/bin/cel" inbox read --for ana --workspace w 2>/dev/null)" "" || return 1
  "$CEL_ROOT/bin/cel" inbox send ana "sent after the read" --from bo --workspace w >/dev/null 2>&1 || return 1
  again="$("$CEL_ROOT/bin/cel" inbox read --for ana --workspace w 2>/dev/null)"
  assert_contains "$again" "sent after the read" || return 1
  assert_eq "$(grep -c 'unread one' <<<"$again")" 0 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

# --- resolve: one id, then --all -------------------------------------------------------
test_resolve_one_across_a_switch_closes_it_once() { _across_resolve_one switch; }
test_resolve_one_across_a_back_closes_it_once() { _across_resolve_one back; }
_across_resolve_one() { # <switch|back>
  _across_box || return 1
  local sib; sib="$(_across_sums)"
  _across_rec 1700000000000000021 root decision bo "a question for root" > "$I/w.jsonl"
  _across_rec 1700000000000000022 root decision bo "another question for root" >> "$I/w.jsonl"
  _across_moment "$1" w || return 1
  _across_start resolve inbox resolve 1700000000000000021 --by bo --workspace w
  _across_waits resolve || { echo "the resolve did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean resolve || return 1
  assert_eq "$(_across_count w '.kind == "resolution" and .ref == "1700000000000000021"')" 1 || return 1
  assert_eq "$(_across_count w '.kind == "resolution" and .ref == "1700000000000000022"')" 0 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

test_resolve_all_across_a_switch_closes_every_open_item_once() { _across_resolve_all switch; }
test_resolve_all_across_a_back_closes_every_open_item_once() { _across_resolve_all back; }
_across_resolve_all() { # <switch|back>
  _across_box || return 1
  local sib; sib="$(_across_sums)"
  _across_rec 1700000000000000031 root decision bo "question one" > "$I/w.jsonl"
  _across_rec 1700000000000000032 root blocked bo "blocker two" >> "$I/w.jsonl"
  _across_rec 1700000000000000033 root status bo "a status is not open" >> "$I/w.jsonl"
  _across_moment "$1" w || return 1
  _across_start resolve inbox resolve --all --for root --by bo --workspace w
  _across_waits resolve || { echo "the resolve did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean resolve || return 1
  assert_eq "$(_across_count w '.kind == "resolution" and .ref == "1700000000000000031"')" 1 || return 1
  assert_eq "$(_across_count w '.kind == "resolution" and .ref == "1700000000000000032"')" 1 || return 1
  assert_eq "$(_across_count w '.kind == "resolution" and .ref == "1700000000000000033"')" 0 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

# --- notice ----------------------------------------------------------------------------
test_notice_across_a_switch_is_filed_once() { _across_notice switch; }
test_notice_across_a_back_is_filed_once() { _across_notice back; }
_across_notice() { # <switch|back>
  _across_box || return 1
  local sib; sib="$(_across_sums)"
  _across_rec 1700000000000000041 root status bo "the mailbox before the $1" > "$I/w.jsonl"
  _across_moment "$1" w || return 1
  _across_start notice inbox notice landed --title "PR landed across the $1" --workspace w
  _across_waits notice || { echo "the notice did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean notice || return 1
  assert_eq "$(grep -c . "$D/notice.out")" 1 || return 1
  assert_eq "$(_across_count w '.routine == true and .title == "PR landed across the '"$1"'"')" 1 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

# --- append: a decision card and the resolution of an older one, as cel decide files them -----
test_append_across_a_switch_files_the_card_and_its_resolution_once() { _across_append switch; }
test_append_across_a_back_files_the_card_and_its_resolution_once() { _across_append back; }
_across_append() { # <switch|back>
  _across_box || return 1
  local sib card res
  sib="$(_across_sums)"
  _across_rec 1700000000000000051 owner decision root "an older card" > "$I/w.jsonl"
  card='{"id":"1700000000000000061","ts":"2026-12-20T11:00:00+11:00","to":"owner","from":"root","kind":"decision","fp":"decide:a card across the '"$1"'","title":"a card across the '"$1"'","message":"a card across the '"$1"'","asker":"root","options":[],"context":"fixture"}'
  res='{"id":"1700000000000000062","ts":"2026-12-20T11:00:00+11:00","kind":"resolution","ref":"1700000000000000051","by":"root","to":"owner","superseded_by":"1700000000000000061","message":"superseded by 1700000000000000061"}'
  printf '%s\n%s\n' "$card" "$res" > "$D/append.in"
  _across_moment "$1" w || return 1
  _across_start append inbox append --workspace w
  _across_waits append || { echo "the append did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean append || return 1
  assert_eq "$(_across_count w '.kind == "decision" and .title == "a card across the '"$1"'"')" 1 || return 1
  assert_eq "$(_across_count w '.kind == "resolution" and .ref == "1700000000000000051"')" 1 || return 1
  assert_eq "$(_across_count w '.kind == "resolution" and .superseded_by == "1700000000000000061"')" 1 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

# The archive of <ws> once the moment is over. A switch leaves the store in charge, and its archive in the store, which
# rt_mail_archived reads. A back leaves the files in charge, and their archive beside the mailbox: rt_mail_archived is not
# used there, since the store's file outlives a back and holds the archive of an earlier switch.
_across_archive() { # <switch|back> <ws>
  if [ "$1" = switch ]; then rt_mail_archived "$2"; else cat "$I/$2.archive.jsonl" 2>/dev/null; fi
}

# --- prune: the dead worker's mail is archived once, the rest stays -------------------------
test_prune_across_a_switch_archives_the_dead_workers_mail_once() { _across_prune switch; }
test_prune_across_a_back_archives_the_dead_workers_mail_once() { _across_prune back; }
_across_prune() { # <switch|back>
  _across_box || return 1
  local sib; sib="$(_across_sums)"
  _across_rec 1700000000000000071 w-wg-1-live status bo "to the living" > "$I/w.jsonl"
  _across_rec 1700000000000000072 w-wg-2-dead status bo "to the departed" >> "$I/w.jsonl"
  _across_rec 1700000000000000073 root status bo "to root" >> "$I/w.jsonl"
  _across_rec 1700000000000000074 w-orch status bo "to the orchestrator" >> "$I/w.jsonl"
  # the roster: the live worker is listed, the dead one is not (as tests/inbox.test.sh's _prune_fixture)
  mkdir -p "$D/bin" || return 1
  cat > "$D/bin/herdr" <<'SH'
#!/usr/bin/env bash
echo '{"result":{"agents":[{"name":"w-wg-1-live"}]}}'
SH
  chmod +x "$D/bin/herdr" || return 1
  export PATH="$D/bin:$PATH"
  _across_moment "$1" w || return 1
  _across_start prune inbox prune --workspace w
  _across_waits prune || { echo "the prune did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean prune || return 1
  assert_eq "$(_across_count w '.message == "to the departed"')" 0 || return 1
  assert_eq "$(_across_count w '.message == "to the living"')" 1 || return 1
  assert_eq "$(_across_count w '.message == "to root"')" 1 || return 1
  assert_eq "$(_across_count w '.message == "to the orchestrator"')" 1 || return 1
  assert_eq "$(_across_archive "$1" w | grep -c 'to the departed')" 1 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

# --- the steward: its writers that turn a failed hold into silence -----------------------
test_steward_remind_across_a_switch_files_its_reminder_once() { _across_steward_remind switch; }
test_steward_remind_across_a_back_files_its_reminder_once() { _across_steward_remind back; }
_across_steward_remind() { # <switch|back>
  _across_steward_box || return 1
  # an old blocker, unread, for an orchestrator that is alive: mail_sweep reminds it
  printf '%s\n' '{"id":"1","ts":"2020-01-01T00:00:00Z","from":"w","to":"bundle-orch","kind":"blocked","message":"credit gone"}' \
    > "$CEL_INBOX_DIR/alpha.jsonl"
  printf '%s\n' '{"result":{"agents":[{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}]}}' > "$SP_ROSTER"
  _across_moment "$1" alpha || return 1
  _across_start steward steward --step mail_sweep
  _across_waits steward || { echo "the steward did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean steward || return 1
  assert_eq "$(_across_count alpha '.from == "steward" and .fp == "remind-unread" and .to == "bundle-orch"')" 1 || return 1
}

test_steward_clear_ids_to_across_a_switch_takes_the_item_down_once() { _across_steward_clear switch; }
test_steward_clear_ids_to_across_a_back_takes_the_item_down_once() { _across_steward_clear back; }
_across_steward_clear() { # <switch|back>
  _across_steward_box || return 1
  # a stalled worker's item names a pane that herdr no longer lists
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") echo '{"result":{"workspaces":[{"workspace_id":"w"}]}}' ;;
  "pane list") echo '{"result":{"panes":[{"pane_id":"w:alive"}]}}' ;;
  *) echo '{}' ;;
esac
SH
  chmod +x "$T/bin/herdr" || return 1
  "$CEL_ROOT/bin/cel" inbox send root "STALLED WORKER WG-1 (w:gone): nothing written for 40m" --from steward \
    --workspace alpha --kind blocked --fp stall-1 >"$D/stall.out" 2>/dev/null || return 1
  local stall; stall="$(cat "$D/stall.out")"
  [ -n "$stall" ] || { echo "the stalled item was not filed"; return 1; }
  _across_moment "$1" alpha || return 1
  _across_start steward steward --step clear_dead_panes
  _across_waits steward || { echo "the steward did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean steward || return 1
  assert_eq "$(_across_count alpha '.kind == "resolution" and .ref == "'"$stall"'"')" 1 || return 1
  assert_eq "$(_across_count alpha '.from == "steward" and .to == "root" and .message == "cleared: pane gone"')" 1 || return 1
}

test_steward_ready_clear_across_a_switch_takes_the_nudge_down_once() { _across_steward_ready switch; }
test_steward_ready_clear_across_a_back_takes_the_nudge_down_once() { _across_steward_ready back; }
_across_steward_ready() { # <switch|back>
  _across_ready_box || return 1
  # lone is auto while the nudge for OT-1 is filed; then it is manual, and the nudge must come down
  sed -i 's/{name: lone, repos: \[gadget\], orchestrator: manual}/{name: lone, repos: [gadget], orchestrator: auto}/' "$SP_FX/alpha/workspace.yaml"
  _across_ready >/dev/null || return 1
  local nudge; nudge="$(jq -r 'select(.fp == "ready-OT-1") | .id' "$CEL_INBOX_DIR/alpha.jsonl" | head -n 1)"
  [ -n "$nudge" ] || { echo "no open nudge to start from"; return 1; }
  printf 'products:\n  - {name: lone, orchestrator: manual}\n' > "$SP_FX/alpha/workspace.local.yaml"
  sed -i "/^ready-OT-1 /d" "$CEL_STEWARD_STATE" 2>/dev/null || true
  _across_moment "$1" alpha || return 1
  _across_start steward steward --step ready_tickets
  _across_waits steward || { echo "the steward did not wait for the $1"; return 1; }
  _across_release || return 1
  _across_clean steward || return 1
  assert_eq "$(_across_count alpha '.kind == "resolution" and .ref == "'"$nudge"'"')" 1 || return 1
  assert_eq "$(_across_count alpha '.from == "steward" and .kind != "resolution" and ((.message // "") | startswith("cleared:"))')" 1 || return 1
}

# The steward's fixture box, as tests/steward-mail.test.sh and tests/steward-small.test.sh build it: alpha and beta
# in the registry, each with its folder, and the steward's stubs. D is a folder of the box.
_across_steward_box() {
  sp_setup || return 1
  D="$T/across"
  mkdir -p "$D" || return 1
  local ws
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  for ws in alpha beta; do
    mkdir -p "$SP_FX/$ws"
    printf 'name: %s\n' "$ws" > "$SP_FX/$ws/workspace.yaml"
    printf '  %s: {path: "%s/%s"}\n' "$ws" "$SP_FX" "$ws" >> "$CEL_REGISTRY"
  done
  mkdir -p "$SP_FX/alpha/products/bundle" "$SP_FX/alpha/repos/lone"
  export CEL_BRIDGE_TEST_STUBS="$SP_STUBS" CEL_STEWARD_WINDOW=0
}

# The ready step's fixture box, as tests/steward-ready.test.sh builds it: alpha owns widget (WG, auto through bundle)
# and gadget (OT, through lone). Linear is a curl on PATH answering $SP_FX/nodes, and the remote's branches a git.
_across_ready_box() {
  sp_setup || return 1
  D="$T/across"
  mkdir -p "$D" || return 1
  local real_git; real_git="$(type -P git)"
  mkdir -p "$SP_FX/alpha/repos/widget" "$SP_FX/alpha/repos/gadget" "$SP_FX/alpha/products/bundle"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  cat > "$SP_FX/alpha/workspace.yaml" <<YAML
name: alpha
tickets: {system: linear, trigger_state: Todo}
products:
  - {name: bundle, repos: [widget], orchestrator: auto}
  - {name: lone, repos: [gadget], orchestrator: manual}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG, linear_team: ALPHA}
  - {name: gadget, url: "git@github.com:someone/gadget.git", prefix: OT, linear_team: ALPHA}
YAML
  printf 'LINEAR_API_KEY=fixture-alpha\n' > "$SP_FX/alpha/env.local"
  printf '%s\n' '[{"identifier":"OT-1","title":"gadget work"}]' > "$SP_FX/nodes"
  cat > "$T/bin/curl" <<SH
#!/usr/bin/env bash
fx="$SP_FX"
url="" body=""
while [ \$# -gt 0 ]; do
  case "\$1" in -d) body="\$2"; shift 2 ;; https://*) url="\$1"; shift ;; *) shift ;; esac
done
cat >/dev/null
team="\$(jq -r .variables.k <<< "\$body")"
n='[]'
if [ -f "\$fx/nodes.\$team" ]; then n="\$(cat "\$fx/nodes.\$team")"; elif [ -f "\$fx/nodes" ]; then n="\$(cat "\$fx/nodes")"; fi
jq -nc --argjson n "\$n" '{data:{issues:{nodes:\$n}}}'
SH
  cat > "$T/bin/git" <<SH
#!/usr/bin/env bash
fx="$SP_FX"
case " \$* " in
  *" ls-remote "*) exit 0 ;;
esac
exec "$real_git" "\$@"
SH
  chmod +x "$T/bin/curl" "$T/bin/git"
  printf '%s\n' '{"result":{"agents":[{"name":"core","agent_status":"idle","pane_id":"w:p1"}]}}' > "$SP_ROSTER"
  export CEL_BRIDGE_TEST_STUBS="$SP_STUBS"
}

# The ready step, run as the steward runs it (its stubs are exported by the box).
_across_ready() { "$CEL_ROOT/bin/cel" steward --step ready_tickets 2>/dev/null; }

# --- together: a sender, a reader and a resolver against one moment ----------------------
test_sender_reader_and_resolver_all_land_across_a_switch() { _across_together switch; }
test_sender_reader_and_resolver_all_land_across_a_back() { _across_together back; }
_across_together() { # <switch|back>
  _across_box || return 1
  local sib n
  sib="$(_across_sums)"
  _across_rec 1700000000000000081 ana decision bo "open for ana" > "$I/w.jsonl"
  _across_rec 1700000000000000082 ana status bo "unread for ana" >> "$I/w.jsonl"
  _across_moment "$1" w || return 1
  _across_start sender inbox send ana "from the sender across the $1" --from bo --workspace w
  _across_start reader inbox read --for ana --workspace w
  _across_start resolver inbox resolve 1700000000000000081 --by bo --workspace w
  for n in sender reader resolver; do
    _across_waits "$n" || { echo "$n did not wait for the $1"; return 1; }
  done
  _across_release || return 1
  for n in sender reader resolver; do _across_clean "$n" || return 1; done
  assert_eq "$(_across_count w '.message == "from the sender across the '"$1"'"')" 1 || return 1
  assert_eq "$(grep -c 'unread for ana' "$D/reader.out")" 1 || return 1
  assert_eq "$(_across_count w '.kind == "resolution" and .ref == "1700000000000000081"')" 1 || return 1
  assert_eq "$(_across_sums)" "$sib" || return 1
}

# --- the refusal that stays: a folder this user may not write -----------------------------
test_a_folder_this_user_may_not_write_is_refused_with_status_1() {
  if [ "$(id -u)" = 0 ]; then
    echo "note: stepped aside: uid 0 is not bound by the modes of a folder"
    return 0
  fi
  _across_box || return 1
  chmod 0555 "$I" || return 1
  local rc=0
  "$CEL_ROOT/bin/cel" inbox send ana "refused" --from bo --workspace w >"$D/refused.out" 2>"$D/refused.err" || rc=$?
  chmod 0755 "$I" || return 1
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$D/refused.err")" "Permission denied" || return 1
  [ ! -e "$I/w.jsonl" ] || { echo "a mailbox was made in a folder that refused it"; return 1; }
}
