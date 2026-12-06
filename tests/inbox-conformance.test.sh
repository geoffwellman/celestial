# shellcheck shell=bash
# ONE MAILBOX, TWO IMPLEMENTATIONS (docs/mailbox-contract.md). The `cel inbox`
# command is Rust; lib/inbox.sh keeps the helpers other bash libraries still
# call: send, append, the unread selector, count, open, and the completion of
# a migration journal. While both exist they must agree on the same files.
#
# tests/fixtures/mailbox/ was written by the bash command before the port:
# a mailbox, cursors (one with holes and a #merged line), a corrupt and a torn
# copy, a migration journal with its backup, and under expect/ the bash
# command's own stdout, stderr and status for each look and read (paths
# written as @INBOX@). The Rust command is held to those bytes; the bash
# helpers are held to the Rust command. This file goes with the last of
# lib/inbox.sh.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/inbox.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install

FX="$CEL_ROOT/tests/fixtures/mailbox"
LEGACY=abcdefghij-abcdefghij-abcdefghi
_cel_inbox() { "$CEL_ROOT/bin/cel" inbox "$@"; }

_conf_box() { # [mailbox-file] -> T, and CEL_INBOX_DIR holding the fixture
  T="$(mktemp -d)"
  CEL_INBOX_DIR="$T/inbox"; export CEL_INBOX_DIR
  mkdir -p "$CEL_INBOX_DIR"
  cp "$FX"/demo.*cursor "$CEL_INBOX_DIR/"
  cp "${1:-$FX/demo.jsonl}" "$CEL_INBOX_DIR/demo.jsonl"
}

# The Rust command answers <name> as the bash command did: the same stdout,
# the same stderr, the same status.
_conf_expect() { # <name> <cel inbox args...>
  local n="$1" rc=0 s; shift
  _cel_inbox "$@" >"$T/out" 2>"$T/err" || rc=$?
  sed -i "s#$CEL_INBOX_DIR#@INBOX@#g" "$T/out" "$T/err"
  for s in out err; do
    cmp -s "$FX/expect/$n.$s" "$T/$s" || {
      echo "$n: $s differs from the bash command's"; diff "$FX/expect/$n.$s" "$T/$s" | head -20; return 1; }
  done
  assert_eq "$rc" "$(cat "$FX/expect/$n.rc")" || { echo "$n: status"; return 1; }
}

test_conformance_looks_answer_as_the_bash_command_did() {
  _conf_box
  local n
  for n in count-root:root count-lane:widget-lane-a; do
    CEL_INBOX_ME=fixture-reader _conf_expect "${n%%:*}" count --for "${n#*:}" --workspace demo || return 1
  done
  CEL_INBOX_ME=fixture-reader _conf_expect read-all-root read --for root --all --workspace demo || return 1
  CEL_INBOX_ME=fixture-reader _conf_expect read-all-root-json read --for root --all --json --workspace demo || return 1
  CEL_INBOX_ME=fixture-reader _conf_expect read-all-lane read --for widget-lane-a --all --workspace demo || return 1
  CEL_INBOX_ME=fixture-reader _conf_expect open-root open --for root --workspace demo || return 1
  CEL_INBOX_ME=fixture-reader _conf_expect open-root-json open --for root --json --workspace demo || return 1
  # looking moved nothing
  cmp -s "$FX/demo.widget-lane-a.cursor" "$CEL_INBOX_DIR/demo.widget-lane-a.cursor" || { echo "a look moved a cursor"; return 1; }
  rm -rf "$T"
}

# A read through a cursor with holes delivers the holes and the mail above
# the mark once, and writes the plain mark the bash read wrote.
test_conformance_reads_move_the_cursor_as_the_bash_command_did() {
  _conf_box
  CEL_INBOX_ME=widget-lane-a _conf_expect read-lane read --for widget-lane-a --workspace demo || return 1
  cmp -s "$FX/expect/read-lane.cursor" "$CEL_INBOX_DIR/demo.widget-lane-a.cursor" || { echo "cursor after read differs"; return 1; }
  CEL_INBOX_ME=widget-lane-a _conf_expect read-lane-again read --for widget-lane-a --workspace demo || return 1
  CEL_INBOX_ME=root _conf_expect read-root-json read --for root --json --workspace demo || return 1
  cmp -s "$FX/expect/read-root-json.cursor" "$CEL_INBOX_DIR/demo.root.cursor" || { echo "root cursor after read differs"; return 1; }
  rm -rf "$T"
}

# The bash selector, count and open (kept for the steward, fleet and triage)
# give the Rust command's answers over the same files.
test_conformance_bash_helpers_agree_with_the_rust_command() {
  _conf_box
  local who b r
  for who in root widget-lane-a; do
    b="$(inbox_unread_json demo "$who" | jq -cs .)"
    r="$(CEL_INBOX_ME="$who" _cel_inbox count --json --for "$who" --workspace demo | jq -c .items)"
    assert_eq "$b" "$r" || { echo "unread set for $who"; return 1; }
    b="$(CEL_INBOX_ME="$who" _inbox_count_one demo "$who")"
    r="$(CEL_INBOX_ME="$who" _cel_inbox count --for "$who" --workspace demo 2>/dev/null)"
    assert_eq "$b" "$r" || { echo "count for $who"; return 1; }
    b="$(_inbox_open_one demo "$who" 1)"
    r="$(_cel_inbox open --for "$who" --json --workspace demo)"
    assert_eq "$b" "$r" || { echo "open for $who"; return 1; }
  done
  rm -rf "$T"
}

# A send from either side writes the same record, says the same thing, and
# rolls a repeat of an open condition into it whichever side opened it.
test_conformance_a_send_from_either_side_writes_the_same_record() {
  _conf_box /dev/null
  local b r ob or eb er
  ob="$(cd /tmp && _inbox_send widget-lane-a "one" --from w9 --kind blocked --fp k1 --workspace demo 2>"$T/eb")"
  or="$(cd /tmp && _cel_inbox send widget-lane-a "one" --from w9 --kind blocked --fp k2 --workspace demo 2>"$T/er")"
  assert_eq "$(sed 's/[0-9]\{19\}/ID/' "$T/eb")" "$(sed 's/[0-9]\{19\}/ID/' "$T/er")" || return 1
  [[ "$ob" =~ ^[0-9]{19}$ ]] && [[ "$or" =~ ^[0-9]{19}$ ]] || { echo "ids: $ob $or"; return 1; }
  b="$(sed -n 1p "$CEL_INBOX_DIR/demo.jsonl" | jq -c '.id = "ID" | .ts = (.ts | length) | .fp = "K"')"
  r="$(sed -n 2p "$CEL_INBOX_DIR/demo.jsonl" | jq -c '.id = "ID" | .ts = (.ts | length) | .fp = "K"')"
  assert_eq "$b" "$r" || return 1
  # a repeat from the other side rolls into each
  eb="$(cd /tmp && _cel_inbox send widget-lane-a "again" --from w9 --kind blocked --fp k1 --workspace demo 2>&1 >/dev/null)"
  er="$(cd /tmp && _inbox_send widget-lane-a "again" --from w9 --kind blocked --fp k2 --workspace demo 2>&1 >/dev/null)"
  assert_contains "$eb" "rolled up into $ob" || return 1
  assert_contains "$er" "rolled up into $or" || return 1
  b="$(sed -n 3p "$CEL_INBOX_DIR/demo.jsonl" | jq -c '.id = "ID" | .ts = "TS" | .ref = "R"')"
  r="$(sed -n 4p "$CEL_INBOX_DIR/demo.jsonl" | jq -c '.id = "ID" | .ts = "TS" | .ref = "R"')"
  assert_eq "$b" "$r" || return 1
  rm -rf "$T"
}

# A resolution written by one side closes the item for the other.
test_conformance_a_resolution_from_either_side_closes_for_the_other() {
  _conf_box
  local ship blocked
  ship="$(jq -r 'select(.message == "ship it?") | .id' "$CEL_INBOX_DIR/demo.jsonl")"
  blocked="$(jq -r 'select(.kind == "blocked") | .id' "$CEL_INBOX_DIR/demo.jsonl")"
  _inbox_append_resolution "$CEL_INBOX_DIR/demo.jsonl" "$ship" root bash-side
  ! _cel_inbox open --for root --workspace demo | grep -q "$ship" || { echo "rust still shows what bash resolved"; return 1; }
  _cel_inbox resolve "$blocked" --by rust-side --workspace demo 2>/dev/null
  ! _inbox_open_one demo root 0 | grep -q "$blocked" || { echo "bash still shows what rust resolved"; return 1; }
  assert_eq "$(_inbox_open_one demo root 0)" "" || return 1
  local err rc=0
  err="$(_cel_inbox resolve "$ship" --workspace demo 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$err" "is already resolved (by bash-side" || return 1
  rm -rf "$T"
}

# A torn last line is unknown, not empty, when nobody holds the lock: both
# sides say corrupt, with the bash command's own words. While a writer holds
# the lock it is a write in flight: Rust counts what is complete, the bash
# helpers still say corrupt (the one difference the contract allows).
test_conformance_a_torn_last_line() {
  _conf_box "$FX/torn.jsonl"
  CEL_INBOX_ME=root _conf_expect count-torn count --for root --workspace demo || return 1
  CEL_INBOX_ME=root _conf_expect read-torn read --for root --workspace demo || return 1
  CEL_INBOX_ME=root _conf_expect read-torn-json read --for root --json --workspace demo || return 1
  CEL_INBOX_ME=root _conf_expect open-torn open --for root --workspace demo || return 1
  cmp -s "$FX/demo.root.cursor" "$CEL_INBOX_DIR/demo.root.cursor" || { echo "a corrupt read moved the cursor"; return 1; }
  local rc=0 n
  CEL_INBOX_ME=root _inbox_count_one demo root >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || return 1
  # a writer mid-append: hold the lock the way every writer takes it
  flock "$CEL_INBOX_DIR/demo.jsonl" sleep 3 & local holder=$!
  sleep 0.5
  rc=0; n="$(CEL_INBOX_ME=root _cel_inbox count --for root --workspace demo 2>"$T/err")" || rc=$?
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_eq "$n" "$(cat "$FX/expect/count-torn.out")" || return 1
  rm -rf "$T"
}

# A complete line that does not parse: both sides fail naming the file, with
# the same floor, and no cursor moves.
test_conformance_a_corrupt_line() {
  _conf_box "$FX/corrupt.jsonl"
  CEL_INBOX_ME=root _conf_expect count-corrupt count --for root --workspace demo || return 1
  CEL_INBOX_ME=root _conf_expect read-corrupt read --for root --workspace demo || return 1
  CEL_INBOX_ME=root _conf_expect read-corrupt-json read --for root --json --workspace demo || return 1
  CEL_INBOX_ME=root _conf_expect open-corrupt open --for root --workspace demo || return 1
  local rc=0 floor
  floor="$(CEL_INBOX_ME=root _inbox_count_one demo root 2>/dev/null)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$floor" "$(cat "$FX/expect/count-corrupt.out")" || return 1
  cmp -s "$FX/demo.root.cursor" "$CEL_INBOX_DIR/demo.root.cursor" || { echo "a corrupt read moved the cursor"; return 1; }
  rm -rf "$T"
}

# A prune rewrites in place under the lock: a reader holding the lock holds
# it back, the inode survives, and mail sent meanwhile lands in the
# rewritten mailbox, readable by both sides.
test_conformance_prune_under_a_reader_rewrites_in_place() {
  _conf_box
  local f ino before
  f="$CEL_INBOX_DIR/demo.jsonl"
  _cel_inbox send gone-worker "for nobody" --from w1 --workspace demo >/dev/null 2>&1
  ino="$(stat -c %i "$f")"
  flock "$f" sleep 2 & local reader=$!
  sleep 0.3
  _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=widget-lane-a _cel_inbox prune --workspace demo >"$T/prune" 2>&1 & local pruner=$!
  sleep 0.3
  ( _inbox_send widget-lane-a "sent during the prune" --from w1 --workspace demo >/dev/null 2>&1 ) & local sender=$!
  sleep 0.3
  before="$(cat "$T/prune")"
  wait "$reader" "$pruner" "$sender"
  assert_eq "$before" "" || { echo "prune did not wait for the reader"; return 1; }
  assert_contains "$(cat "$T/prune")" "archived 1 message(s)" || return 1
  assert_eq "$(stat -c %i "$f")" "$ino" || { echo "prune replaced the mailbox"; return 1; }
  [[ "$(cat "$CEL_INBOX_DIR/demo.generation" 2>/dev/null)" =~ ^[1-9][0-9]*$ ]] || { echo "prune did not move the generation"; return 1; }
  assert_eq "$(jq -r .to "$CEL_INBOX_DIR/demo.archive.jsonl")" gone-worker || return 1
  assert_contains "$(inbox_unread_json demo widget-lane-a | jq -r .message)" "sent during the prune" || return 1
  assert_contains "$(CEL_INBOX_ME=x _cel_inbox read --for widget-lane-a --all --workspace demo)" "sent during the prune" || return 1
  rm -rf "$T"
}

_conf_journal() { # -> a box holding the journal fixture, its journal pointing at its own backup
  T="$(mktemp -d)"
  CEL_INBOX_DIR="$T/inbox"; export CEL_INBOX_DIR
  mkdir -p "$CEL_INBOX_DIR" "$T/bak"
  cp "$FX"/journal/demo.* "$CEL_INBOX_DIR/"
  cp "$FX"/journal/bak/* "$T/bak/"
  sed -i "s#@BAK@#$T/bak#" "$CEL_INBOX_DIR/demo.migrate.pending"
}
_conf_journal_done() { # the mailbox (but its last, new line) and cursors are the bash completion's
  local c g
  [ ! -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "journal left behind"; return 1; }
  # the mailbox was rewritten in place, so its generation moved: every
  # unread index taken before is stale (docs/mailbox-contract.md)
  g="$(cat "$CEL_INBOX_DIR/demo.generation" 2>/dev/null)" || g=0
  [[ "$g" =~ ^[1-9][0-9]*$ ]] || { echo "the rewrite left the generation at '$g'"; return 1; }
  assert_eq "$(sed '$d' "$CEL_INBOX_DIR/demo.jsonl")" "$(sed '$d' "$FX/journal/expect/demo.jsonl")" || return 1
  for c in "$FX"/journal/expect/*.cursor; do
    cmp -s "$c" "$CEL_INBOX_DIR/${c##*/}" || { echo "cursor ${c##*/} differs"; return 1; }
  done
  [ ! -e "$CEL_INBOX_DIR/demo.$LEGACY.cursor" ] || { echo "legacy cursor left"; return 1; }
}

# A migration journal left behind is finished, the same way, by whichever
# side takes the lock next.
test_conformance_a_journal_left_behind_is_finished_by_either_side() {
  _conf_journal
  _inbox_append "$CEL_INBOX_DIR/demo.jsonl" '{"id":"1999999999000000001","to":"root","kind":"status","message":"bash"}'
  _conf_journal_done || return 1
  rm -rf "$T"
  _conf_journal
  _cel_inbox send root "rust" --kind escalation --workspace demo >/dev/null 2>&1
  _conf_journal_done || return 1
  rm -rf "$T"
}

# A journal that cannot be finished refuses the operation on either side:
# nothing is appended to the mailbox it would have rewritten, and the
# journal stays for the next lock holder. Here the generation cannot move
# (its temporary file is a directory), so the rewrite never begins.
test_conformance_a_journal_that_cannot_be_finished_refuses_the_write() {
  local rc
  _conf_journal
  mkdir "$CEL_INBOX_DIR/demo.generation.tmp"
  cp "$CEL_INBOX_DIR/demo.jsonl" "$T/before"
  rc=0; _inbox_append "$CEL_INBOX_DIR/demo.jsonl" '{"id":"1999999999000000001","to":"root","kind":"status","message":"bash"}' 2>/dev/null || rc=$?
  [ "$rc" -ne 0 ] || { echo "bash appended past a journal it could not finish"; return 1; }
  cmp -s "$T/before" "$CEL_INBOX_DIR/demo.jsonl" || { echo "bash changed the mailbox"; return 1; }
  [ -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "bash dropped the journal"; return 1; }
  rc=0; _cel_inbox send root "rust" --kind escalation --workspace demo >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "rust sent past a journal it could not finish"; return 1; }
  cmp -s "$T/before" "$CEL_INBOX_DIR/demo.jsonl" || { echo "rust changed the mailbox"; return 1; }
  [ -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "rust dropped the journal"; return 1; }
  rm -rf "$T"
}

# The journal fixture's mailbox before any migration, as `migrate --apply
# --only` accepts it: the legacy name holds no cursor of its own (that would
# be a trace of a second identity), but another reader reads both names.
_conf_premigrate() { # -> T, CEL_INBOX_DIR
  T="$(mktemp -d)"
  CEL_INBOX_DIR="$T/inbox"; export CEL_INBOX_DIR
  mkdir -p "$CEL_INBOX_DIR"
  cp "$FX"/journal/bak/demo.* "$CEL_INBOX_DIR/"
  mv "$CEL_INBOX_DIR/demo.$LEGACY.cursor" "$CEL_INBOX_DIR/demo.$LEGACY.monitor.cursor"
  cp "$CEL_INBOX_DIR/demo.$LEGACY-.cursor" "$CEL_INBOX_DIR/demo.$LEGACY-.monitor.cursor"
}
_conf_migrate() { # [fail stage] -> the command's status
  local rc=0
  _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD="$LEGACY-" CEL_INBOX_MIGRATE_FAIL="${1:-}" \
    _cel_inbox migrate --workspace demo --apply --only "$LEGACY" >/dev/null 2>&1 || rc=$?
  return "$rc"
}
_conf_state() { # the mailbox and every cursor, one text
  local c
  cat "$CEL_INBOX_DIR/demo.jsonl"
  for c in "$CEL_INBOX_DIR"/demo.*.cursor; do printf '== %s\n' "${c##*/}"; cat "$c"; echo; done
}

# A Rust migration killed at any step is finished by the next bash writer,
# with the result an uninterrupted migration gives.
test_conformance_a_rust_migration_killed_anywhere_is_finished_by_a_bash_writer() {
  local stage rc want
  _conf_premigrate
  _conf_migrate || { echo "the uninterrupted migration failed"; return 1; }
  _inbox_append "$CEL_INBOX_DIR/demo.jsonl" '{"id":"1999999999000000001","to":"root","kind":"status","message":"bash"}'
  want="$(_conf_state)"
  assert_contains "$want" '"legacy_to":"'"$LEGACY"'"' || return 1
  assert_contains "$want" "#merged $LEGACY" || return 1
  rm -rf "$T"
  for stage in pending file-partial file cursor-1 cursors; do
    _conf_premigrate
    rc=0; _conf_migrate "$stage" || rc=$?
    assert_eq "$rc" 99 || { echo "stage $stage did not die"; return 1; }
    [ -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "stage $stage left no journal"; return 1; }
    _inbox_append "$CEL_INBOX_DIR/demo.jsonl" '{"id":"1999999999000000001","to":"root","kind":"status","message":"bash"}'
    [ ! -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "stage $stage: journal left behind"; return 1; }
    assert_eq "$(_conf_state)" "$want" || { echo "after a kill at $stage"; return 1; }
    rm -rf "$T"
  done
}

# Runs "<fn> <i>" for i = 1..n in parallel, every writer released at the same
# instant (tests/steward.test.sh's barrier).
_conf_barrier_run() { # <n> <fn>
  local n="$1" fn="$2" i ready
  mkfifo "$T/ready"; exec 7<>"$T/ready"
  exec 8>"$T/gate"; flock -x 8
  for i in $(seq 1 "$n"); do
    ( exec 8>&-; exec 9<"$T/gate"; printf 'r\n' >&7; flock -s 9; "$fn" "$i" ) &
  done
  for i in $(seq 1 "$n"); do read -r -u 7 ready; done
  exec 8>&-
  wait
  exec 7>&-
}
_conf_send_either() { # <i>: odd from bash, even from Rust
  if [ $(( $1 % 2 )) -eq 1 ]; then
    _inbox_send widget-lane-a "bash writer $1" --from "w$1" --workspace demo >/dev/null 2>&1
  else
    _cel_inbox send widget-lane-a "rust writer $1" --from "w$1" --workspace demo >/dev/null 2>&1
  fi
}

# Bash and Rust writers released together lose nothing and tear nothing:
# every line parses, every id is unique and fixed-width.
test_conformance_mixed_writers_under_a_barrier_lose_nothing() {
  _conf_box /dev/null
  _conf_barrier_run 16 _conf_send_either
  local f="$CEL_INBOX_DIR/demo.jsonl"
  assert_eq "$(wc -l < "$f" | tr -d ' ')" 16 || return 1
  assert_eq "$(jq -r .id "$f" | grep -cE '^[0-9]{19}$')" 16 || return 1
  assert_eq "$(jq -r .id "$f" | sort -u | wc -l | tr -d ' ')" 16 || return 1
  assert_eq "$(jq -r .from "$f" | sort -u | wc -l | tr -d ' ')" 16 || return 1
  assert_eq "$(CEL_INBOX_ME=widget-lane-a _cel_inbox count --workspace demo)" 16 || return 1
  assert_eq "$(CEL_INBOX_ME=widget-lane-a _inbox_count_one demo widget-lane-a)" 16 || return 1
  rm -rf "$T"
}

_conf_same_condition() { # <i>: one condition, said by bash and Rust at once
  if [ $(( $1 % 2 )) -eq 1 ]; then
    _inbox_send root "still down ($1)" --kind blocked --from steward --fp db-down --workspace demo >/dev/null 2>&1
  else
    _cel_inbox send root "still down ($1)" --kind blocked --from steward --fp db-down --workspace demo >/dev/null 2>&1
  fi
}

# One condition said by both sides at once opens one item: the lookup and
# the append hold one lock, whichever side holds it.
test_conformance_mixed_writers_of_one_condition_open_one_item() {
  _conf_box /dev/null
  _conf_barrier_run 12 _conf_same_condition
  assert_eq "$(_inbox_open_fp_ids demo db-down steward root | grep -c .)" 1 || return 1
  assert_eq "$(_cel_inbox open --for root --json --workspace demo | jq -r .count)" 12 || return 1
  assert_eq "$(jq -r 'select(.kind == "update") | .ref' "$CEL_INBOX_DIR/demo.jsonl" | sort -u | grep -c .)" 1 || return 1
  rm -rf "$T"
}

# A prune under a live watcher announces nothing again: the kept lines are
# written over the start of the file before it is cut, so the watcher never
# sees it empty and re-reads it from the top. With strace the write of the
# kept lines is held back 0.8s, a window a truncate-first prune would leave
# the watcher looking at an empty file. New mail after the prune is still
# announced, once.
test_conformance_a_prune_under_a_live_watch_re_announces_nothing() {
  _conf_box
  export XDG_RUNTIME_DIR="$T/run"; mkdir -p "$XDG_RUNTIME_DIR"
  _cel_inbox send gone-worker "for nobody" --from w1 --workspace demo >/dev/null 2>&1
  sleep 60 & local parent=$!
  CEL_INBOX_ME=root CEL_INBOX_NOTIFY=0 _cel_inbox watch --for root --workspace demo --parent "$parent" > "$T/watch" 2>&1 &
  local w=$! slow=()
  command -v strace >/dev/null 2>&1 \
    && slow=(strace -f -qq -o /dev/null -e trace=pwrite64 -e inject=pwrite64:delay_enter=800000)
  sleep 1
  _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=widget-lane-a "${slow[@]}" "$CEL_ROOT/bin/cel" inbox prune --workspace demo >/dev/null 2>&1
  sleep 1
  _cel_inbox send root "after the prune" --kind escalation --from w2 --workspace demo >/dev/null 2>&1
  sleep 1.5
  kill "$parent" 2>/dev/null || true; wait "$parent" 2>/dev/null || true; wait "$w" 2>/dev/null || true
  assert_eq "$(cat "$T/watch")" "INBOX escalation from w2: after the prune  (cel inbox read --for root)" || return 1
  assert_contains "$(cat "$CEL_INBOX_DIR/demo.archive.jsonl")" "for nobody" || return 1
  rm -rf "$T"
}

_conf_fingerprint() { # <rows as JSON lines on stdin> -> the idle-mail hook's sha256 of them
  python3 -c 'import hashlib, json, sys
rows = [json.loads(l) for l in sys.stdin.read().splitlines()]
print(hashlib.sha256(json.dumps(rows, sort_keys=True, separators=(",", ":")).encode()).hexdigest() if rows else "none")'
}

# The idle-mail hook fingerprints the RECIPIENT's unread rows. It used to
# take them from the bash inbox_unread_json and now takes `count --json`'s
# items: for every reader, whoever asks - here a monitor that has itself
# read the lane's mail, which moves only its own cursor - the two give the
# same fingerprint, so a hook upgraded mid-session neither re-wakes nor
# goes quiet.
test_conformance_count_json_items_fingerprint_as_inbox_unread_json() {
  _conf_box
  _cel_inbox send widget-lane-a "a second for the lane" --from w1 --workspace demo >/dev/null 2>&1
  _cel_inbox send all "for everyone" --from w2 --workspace demo >/dev/null 2>&1
  CEL_INBOX_ME=monitor _cel_inbox read --for widget-lane-a --workspace demo >/dev/null 2>&1
  local who old new
  for who in root widget-lane-a nobody; do
    old="$(inbox_unread_json demo "$who" | _conf_fingerprint)"
    new="$(CEL_INBOX_ME=monitor _cel_inbox count --json --for "$who" --workspace demo | jq -c '.items[]' | _conf_fingerprint)"
    assert_eq "$new" "$old" || { echo "fingerprints differ for $who"; return 1; }
  done
  assert_eq "$(inbox_unread_json demo nobody | grep -c . || true)" "2" || return 1
  rm -rf "$T"
}

# What `cel inbox send` says is a contract, not decoration: the disk
# controller (cel-disk) counts an alert as delivered only when the output
# holds `queued for <recipient> in <workspace>`. Byte for byte, as the bash
# helper says it: the line on stderr, ending with the mailbox it wrote to (a
# send into a scratch mailbox must show where it went), the new id alone on
# stdout; a repeat of an open condition says `rolled up into <id> for <to>
# in <ws>`, with its mailbox too.
test_conformance_send_says_queued_byte_for_byte() {
  _conf_box /dev/null
  local ok=$'  \033[32m✓\033[0m ' out err id
  out="$(_cel_inbox send celestial-disk-cleanup "disk is low" --from steward --workspace demo 2>"$T/err")"
  assert_eq "$(cat "$T/err")" "${ok}queued for celestial-disk-cleanup in demo, mailbox $CEL_INBOX_DIR/demo.jsonl" || return 1
  [[ "$out" =~ ^[0-9]{19}$ ]] || { echo "stdout is not one id: [$out]"; return 1; }
  out="$(_inbox_send celestial-disk-cleanup "disk is low" --from steward --workspace demo 2>"$T/err.bash")"
  assert_eq "$(od -c "$T/err")" "$(od -c "$T/err.bash")" || return 1
  id="$(_cel_inbox send root "held" --kind blocked --from steward --fp disk-low --workspace demo 2>/dev/null)"
  out="$(_cel_inbox send root "held again" --kind blocked --from steward --fp disk-low --workspace demo 2>"$T/err")"
  assert_eq "$(cat "$T/err")" "${ok}rolled up into $id for root in demo, mailbox $CEL_INBOX_DIR/demo.jsonl" || return 1
  assert_eq "$out" "$id" || return 1
  rm -rf "$T"
}
