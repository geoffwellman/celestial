# shellcheck shell=bash
# ONE MAILBOX, OLD PATH AND NEW (docs/mailbox-contract.md). Bash libraries
# once mailed through lib/inbox.sh's helpers - send, append, the unread
# selector, count, open, the open items of a condition, where a mailbox is,
# who reads it, and the completion of a migration journal. They are deleted:
# every caller now goes through `cel inbox` (Rust; cmd_inbox in lib/rt.sh),
# its verbs `append`, `path`, `mail` and `open --fp` included. Mail a box
# filed or read before the change and mail filed or read after it must be
# the same, so the old helpers are kept here, exactly as they last were, and
# held to the new path: the same records, the same cursors, byte for byte,
# and nothing lost or doubled while both write at once.
#
# tests/fixtures/mailbox/ was written by the bash command before the port:
# a mailbox, cursors (one with holes and a #merged line), a corrupt and a torn
# copy, a migration journal with its backup, and under expect/ the bash
# command's own stdout, stderr and status for each look and read (paths
# written as @INBOX@). The Rust command is held to those bytes.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install

FX="$CEL_ROOT/tests/fixtures/mailbox"
LEGACY=abcdefghij-abcdefghij-abcdefghi
_cel_inbox() { "$CEL_ROOT/bin/cel" inbox "$@"; }

# THE OLD PATH: lib/inbox.sh and lib/inbox-migrate.sh at INBOX_BASH_BASE, the
# last commit that had them, unpacked once per run beside this checkout (its
# lib/ alone). Its tests/run.sh is this runner, so the helpers know they run
# under the suite as ours do.
INBOX_BASH_BASE=171daa5d59991e1e7e4aee1c91ff2afb4540667a
_conf_old_lib() { # -> CONF_OLD
  CONF_OLD="${TMPDIR:-/tmp}/inbox-bash-$INBOX_BASH_BASE"
  [ ! -f "$CONF_OLD/lib/inbox.sh" ] || return 0
  git -C "$CEL_ROOT" cat-file -e "$INBOX_BASH_BASE^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$INBOX_BASH_BASE" 2>/dev/null || true
  local tmp; tmp="$(mktemp -d "${TMPDIR:-/tmp}/inbox-bash.XXXXXX")"
  # THE OLD TREE JUDGES THE SUITE AS THIS CHECKOUT DOES. The base's own cel_under_suite proves the suite by
  # ancestry, which no fenced test satisfies (its runner is outside the namespace), so its helpers would refuse
  # this run's CEL_INBOX_DIR as a leftover. This checkout's cel_under_suite (the token proof) is appended after
  # it: the later definition is the one that runs.
  { git -C "$CEL_ROOT" archive "$INBOX_BASH_BASE" lib | tar -x -C "$tmp"; } \
    && mkdir -p "$tmp/tests" && ln -s "$CEL_ROOT/tests/run.sh" "$tmp/tests/run.sh" \
    && sed -n '/^cel_under_suite() {/,/^}/p; /^suite_token_locked() {/,/^}/p' "$CEL_ROOT/lib/common.sh" >> "$tmp/lib/common.sh" \
    || { rm -rf "$tmp"; return 1; }
  mv -T "$tmp" "$CONF_OLD" 2>/dev/null || rm -rf "$tmp"   # unpacked meanwhile by another test
  [ -f "$CONF_OLD/lib/inbox.sh" ]
}
_conf_old_lib || echo "the old bash helpers ($INBOX_BASH_BASE) could not be unpacked" >&2
# <helper> <args...>: one old bash helper, in a bash of its own that sources
# the old libraries alone, as the old callers did
_old() {
  CEL_ROOT="$CONF_OLD" bash -c '. "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/inbox.sh"; "$@"' _old "$@"
}

_conf_box() { # [mailbox-file] -> T, and CEL_INBOX_DIR holding the fixture
  T="$(mktemp -d)"
  CEL_INBOX_DIR="$T/inbox"; export CEL_INBOX_DIR
  mkdir -p "$CEL_INBOX_DIR"
  cp "$FX"/demo.*cursor "$CEL_INBOX_DIR/"
  cp "${1:-$FX/demo.jsonl}" "$CEL_INBOX_DIR/demo.jsonl"
}

# What a repeat says of itself is meant to differ since b232: what is new and a dated total, where the bash
# said (×N). Only that is put back, total and all, so every other byte is still compared.
_conf_repeat_as_before() { # <file>
  sed -i -E \
    -e 's/(↻ [^ ]+) \((([0-9]+ of )?[0-9]+ new, )?([0-9]+) (since [0-9]+ [A-Z][a-z][a-z]|in all)\): /\1 (×\4): /' \
    -e '/"kind":"update"/s/,"said":"(([0-9]+ of )?[0-9]+ new, )?[0-9]+ (since [0-9]+ [A-Z][a-z][a-z]|in all)"\}$/}/' "$1"
}

# The Rust command answers <name> as the bash command did: the same stdout,
# the same stderr, the same status.
_conf_expect() { # <name> <cel inbox args...>
  local n="$1" rc=0 s; shift
  _cel_inbox "$@" >"$T/out" 2>"$T/err" || rc=$?
  sed -i "s#$CEL_INBOX_DIR#@INBOX@#g" "$T/out" "$T/err"
  _conf_repeat_as_before "$T/out"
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

# Every look a bash library made through the old helpers gives, through the
# new path, the same answer over the same files: the unread rows (now what
# `count --json` and `open --ranked` hand on), the count, the open items,
# the open items of one condition (`open --fp`), where a mailbox is and
# whether it is known (`path`), and a recipient's facts with who reads it
# (`mail`). Byte for byte, on a mailbox with a cursor full of holes.
test_conformance_old_looks_and_new_verbs_give_the_same_answers() {
  _conf_box
  export _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=$'core\nwidget-lane-a'
  _cel_inbox send root "still dry" --kind blocked --from steward --fp quota-dry --workspace demo >/dev/null 2>&1
  _cel_inbox send widget-lane-a "dry for you too" --kind blocked --from steward --fp quota-dry --workspace demo >/dev/null 2>&1
  local who b r o n
  for who in root widget-lane-a nobody; do
    _old inbox_unread_json demo "$who" > "$T/old"
    CEL_INBOX_ME="$who" _cel_inbox count --json --for "$who" --workspace demo | jq -c '.items[]' > "$T/new"
    cmp -s "$T/old" "$T/new" || { echo "unread rows for $who"; diff "$T/old" "$T/new"; return 1; }
    b="$(CEL_INBOX_ME="$who" _old _inbox_count_one demo "$who")"
    r="$(CEL_INBOX_ME="$who" _cel_inbox count --for "$who" --workspace demo 2>/dev/null)"
    assert_eq "$b" "$r" || { echo "count for $who"; return 1; }
    _old _inbox_open_one demo "$who" 1 > "$T/old"
    _cel_inbox open --for "$who" --json --workspace demo > "$T/new"
    cmp -s "$T/old" "$T/new" || { echo "open for $who"; diff "$T/old" "$T/new"; return 1; }
    _old _inbox_open_fp_ids demo quota-dry steward "$who" > "$T/old"
    _cel_inbox open --fp quota-dry --from steward --for "$who" --workspace demo > "$T/new"
    cmp -s "$T/old" "$T/new" || { echo "open --fp for $who"; diff "$T/old" "$T/new"; return 1; }
    o="$(CEL_INBOX_ME=monitor _old inbox_mail_json demo "$who")"
    n="$(CEL_INBOX_ME=monitor _cel_inbox mail --for "$who" --workspace demo)"
    assert_eq "$(jq -c '[.to_root_unread, .reader]' <<<"$o")" "$(jq -c '[.unread, .reader]' <<<"$n")" || { echo "mail for $who"; return 1; }
    # the oldest unread's age, read a moment apart
    [ "$(jq -n --argjson o "$o" --argjson n "$n" '($n.oldest_secs - $o.oldest_secs) | fabs <= 2')" = true ] \
      || { echo "oldest unread for $who: $o / $n"; return 1; }
  done
  # every open item of a condition, any reader, and one sent before roll-up
  printf '%s\n' '{"id":"1999999999000000001","to":"root","from":"steward","kind":"blocked","fp":"quota-dry","message":"pre roll-up"}' >> "$CEL_INBOX_DIR/demo.jsonl"
  assert_eq "$(_old _inbox_open_fp_ids demo quota-dry)" "$(_cel_inbox open --fp quota-dry --workspace demo)" || return 1
  assert_eq "$(_old _inbox_open_fp_ids demo quota-dry | wc -l)" 3 || return 1
  assert_eq "$(_old _inbox_file demo)" "$(_cel_inbox path --workspace demo)" || return 1
  assert_eq "$(_old _inbox_dir)" "$(_cel_inbox path --dir)" || return 1
  for who in demo ghost; do
    b=false; ! _old _inbox_ws_known "$who" || b=true
    assert_eq "$b" "$(_cel_inbox path --workspace "$who" --json | jq -r .known)" || { echo "known $who"; return 1; }
  done
  # looking moved nothing
  cmp -s "$FX/demo.widget-lane-a.cursor" "$CEL_INBOX_DIR/demo.widget-lane-a.cursor" || { echo "a look moved a cursor"; return 1; }
  rm -rf "$T"
}

# Mail filed through the old helpers and through the new verbs is the same
# mail. Two copies of one box: every write made through the old path in one
# and through the new in the other, in the same order.
#   - records a caller forms itself (`cel decide`'s question, the question
#     that supersedes it together with its resolution, an answer, a
#     confirmation): _inbox_append then, `cel inbox append` now - byte for
#     byte, as is every cursor a migration journal's completion writes (its
#     generation is a clock reading, `date +%s%N`: moved on both sides);
#   - mail the inbox forms (a send, a repeat that rolls up, a status, a
#     resolution): _inbox_send / _inbox_append_resolution then, `cel inbox
#     send` / `resolve` now - byte for byte but for each record's id and time,
#     which are the clock's: ids are numbered by first sight and times
#     blanked, in the mailbox and in every cursor alike.
# Then both are read (`cel inbox read`, the reader's cursor): the same mail
# is delivered, and the cursors left are the same.
_conf_snapshot() { # <inbox dir> -> the mailbox and its cursors, ids numbered by first sight, times blanked
  local f
  for f in "$1/demo.jsonl" "$1"/demo.*cursor; do
    [ -f "$f" ] || continue
    printf '== %s\n' "${f##*/}"; cat "$f"; printf '\n'
  done | awk '{
    line = $0; out = ""
    while (match(line, /[0-9]{19}/)) {
      id = substr(line, RSTART, RLENGTH)
      if (!(id in n)) n[id] = ++k
      out = out substr(line, 1, RSTART - 1) "<id" n[id] ">"
      line = substr(line, RSTART + RLENGTH)
    }
    out = out line
    gsub(/"ts":"[^"]*"/, "\"ts\":\"<ts>\"", out)
    print out
  }'
}
test_conformance_old_and_new_writers_file_the_same_records_and_cursors() {
  _conf_journal
  local A="$CEL_INBOX_DIR" B="$T/new" q s u a c
  cp -a "$A" "$B"
  q='{"id":"1999999999000000101","ts":"2026-12-01T09:00:00+11:00","to":"owner","from":"widget-orch","kind":"decision","fp":"decide:ship v2?","title":"ship v2?","options":[{"label":"ship","effect":"it ships"}],"recommended":1,"context":"caf\u00e9 \"quoted\"","asker":"widget-orch","message":"ship v2?"}'
  s='{"id":"1999999999000000102","ts":"2026-12-01T09:01:00+11:00","to":"owner","from":"widget-orch","kind":"decision","fp":"decide:ship v2 now?","title":"ship v2 now?","asker":"widget-orch","message":"ship v2 now?"}
{"id":"1999999999000000103","ts":"2026-12-01T09:01:00+11:00","kind":"resolution","ref":"1999999999000000101","by":"widget-orch","to":"owner","superseded_by":"1999999999000000102","message":"superseded by 1999999999000000102"}'
  u='{"id":"1999999999000000104","ts":"2026-12-01T09:02:00+11:00","to":"owner","from":"widget-orch","kind":"update","ref":"1999999999000000102","title":"ship v2 now?","message":"ship v2 now?"}'
  a='{"id":"1999999999000000105","ts":"2026-12-01T09:03:00+11:00","kind":"resolution","ref":"1999999999000000102","by":"owner","to":"owner","message":"resolved by owner","answer":"ship"}'
  c='{"id":"1999999999000000106","ts":"2026-12-01T09:04:00+11:00","kind":"confirm","ref":"1999999999000000102","by":"widget-orch","to":"owner","message":"still needed, per widget-orch"}'
  local rec
  for rec in "$q" "$s" "$u" "$a" "$c"; do
    CEL_INBOX_DIR="$A" _old _inbox_append "$A/demo.jsonl" "$rec" || { echo "the old append failed"; return 1; }
    printf '%s\n' "$rec" | CEL_INBOX_DIR="$B" _cel_inbox append --workspace demo || { echo "the new append failed"; return 1; }
  done
  # the journal both finished, and the caller's records, are the same bytes
  [ ! -e "$A/demo.migrate.pending" ] && [ ! -e "$B/demo.migrate.pending" ] || { echo "a journal was left"; return 1; }
  cmp -s "$A/demo.jsonl" "$B/demo.jsonl" || { echo "the appended mailboxes differ"; diff "$A/demo.jsonl" "$B/demo.jsonl"; return 1; }
  local x
  for x in "$A"/demo.*cursor; do
    cmp -s "$x" "$B/${x##*/}" || { echo "${x##*/} differs"; return 1; }
  done
  [[ "$(cat "$A/demo.generation")" =~ ^[1-9][0-9]*$ ]] && [[ "$(cat "$B/demo.generation")" =~ ^[1-9][0-9]*$ ]] \
    || { echo "a completion did not move the generation"; return 1; }
  [ "$(cd "$A" && ls)" = "$(cd "$B" && ls)" ] || { echo "the boxes hold different files"; return 1; }
  # mail the inbox forms
  local oa ob na nb
  oa="$(cd /tmp && CEL_INBOX_DIR="$A" _old _inbox_send widget-lane-a "the gate is red" --from w9 --kind blocked --fp gate-red --workspace demo 2>/dev/null)"
  na="$(cd /tmp && CEL_INBOX_DIR="$B" _cel_inbox send widget-lane-a "the gate is red" --from w9 --kind blocked --fp gate-red --workspace demo 2>/dev/null)"
  ob="$(cd /tmp && CEL_INBOX_DIR="$A" _old _inbox_send widget-lane-a "the gate is still red" --from w9 --kind blocked --fp gate-red --workspace demo 2>/dev/null)"
  nb="$(cd /tmp && CEL_INBOX_DIR="$B" _cel_inbox send widget-lane-a "the gate is still red" --from w9 --kind blocked --fp gate-red --workspace demo 2>/dev/null)"
  [ "$ob" = "$oa" ] && [ "$nb" = "$na" ] || { echo "a repeat did not roll up: $oa $ob / $na $nb"; return 1; }
  ( cd /tmp && CEL_INBOX_DIR="$A" _old _inbox_send root "a status, from the lane" --from widget-lane-a --workspace demo ) >/dev/null 2>&1
  ( cd /tmp && CEL_INBOX_DIR="$B" _cel_inbox send root "a status, from the lane" --from widget-lane-a --workspace demo ) >/dev/null 2>&1
  CEL_INBOX_DIR="$A" _old _inbox_append_resolution "$A/demo.jsonl" "$oa" widget-lane-a steward
  CEL_INBOX_DIR="$B" _cel_inbox resolve "$na" --by steward --workspace demo >/dev/null 2>&1
  [ "$(_conf_snapshot "$A")" = "$(_conf_snapshot "$B")" ] \
    || { echo "the boxes differ:"; diff <(_conf_snapshot "$A") <(_conf_snapshot "$B"); return 1; }
  # read through, by the reader's own cursor: the same mail, the same cursors
  local who
  for who in root widget-lane-a; do
    CEL_INBOX_DIR="$A" CEL_INBOX_ME="$who" _cel_inbox read --for "$who" --json --workspace demo > "$T/read.old" 2>/dev/null
    CEL_INBOX_DIR="$B" CEL_INBOX_ME="$who" _cel_inbox read --for "$who" --json --workspace demo > "$T/read.new" 2>/dev/null
    [ -s "$T/read.old" ] || { echo "nothing was delivered to $who"; return 1; }
    [ "$(cat "$T/read.old" | sed -E 's/[0-9]{19}/<id>/g; s/"ts":"[^"]*"/"ts":"<ts>"/g')" = \
      "$(cat "$T/read.new" | sed -E 's/[0-9]{19}/<id>/g; s/"ts":"[^"]*"/"ts":"<ts>"/g')" ] \
      || { echo "$who was delivered different mail"; diff "$T/read.old" "$T/read.new"; return 1; }
  done
  [ "$(_conf_snapshot "$A")" = "$(_conf_snapshot "$B")" ] \
    || { echo "the cursors differ after the read:"; diff <(_conf_snapshot "$A") <(_conf_snapshot "$B"); return 1; }
  rm -rf "$T"
}

# A send from either side writes the same record, says the same thing, and
# rolls a repeat of an open condition into it whichever side opened it.
test_conformance_a_send_from_either_side_writes_the_same_record() {
  _conf_box /dev/null
  local b r ob or eb er
  ob="$(cd /tmp && _old _inbox_send widget-lane-a "one" --from w9 --kind blocked --fp k1 --workspace demo 2>"$T/eb")"
  or="$(cd /tmp && _cel_inbox send widget-lane-a "one" --from w9 --kind blocked --fp k2 --workspace demo 2>"$T/er")"
  assert_eq "$(sed 's/[0-9]\{19\}/ID/' "$T/eb")" "$(sed 's/[0-9]\{19\}/ID/' "$T/er")" || return 1
  [[ "$ob" =~ ^[0-9]{19}$ ]] && [[ "$or" =~ ^[0-9]{19}$ ]] || { echo "ids: $ob $or"; return 1; }
  b="$(sed -n 1p "$CEL_INBOX_DIR/demo.jsonl" | jq -c '.id = "ID" | .ts = (.ts | length) | .fp = "K"')"
  r="$(sed -n 2p "$CEL_INBOX_DIR/demo.jsonl" | jq -c '.id = "ID" | .ts = (.ts | length) | .fp = "K"')"
  assert_eq "$b" "$r" || return 1
  # a repeat from the other side rolls into each
  eb="$(cd /tmp && _cel_inbox send widget-lane-a "again" --from w9 --kind blocked --fp k1 --workspace demo 2>&1 >/dev/null)"
  er="$(cd /tmp && _old _inbox_send widget-lane-a "again" --from w9 --kind blocked --fp k2 --workspace demo 2>&1 >/dev/null)"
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
  _old _inbox_append_resolution "$CEL_INBOX_DIR/demo.jsonl" "$ship" root bash-side
  ! _cel_inbox open --for root --workspace demo | grep -q "$ship" || { echo "rust still shows what bash resolved"; return 1; }
  _cel_inbox resolve "$blocked" --by rust-side --workspace demo 2>/dev/null
  ! _old _inbox_open_one demo root 0 | grep -q "$blocked" || { echo "bash still shows what rust resolved"; return 1; }
  assert_eq "$(_old _inbox_open_one demo root 0)" "" || return 1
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
  CEL_INBOX_ME=root _old _inbox_count_one demo root >/dev/null 2>&1 || rc=$?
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
  floor="$(CEL_INBOX_ME=root _old _inbox_count_one demo root 2>/dev/null)" || rc=$?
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
  # CHANGED (b296): unread mail to a gone worker stays 30 days now; the worker has read it, so the prune takes it
  CEL_INBOX_ME=gone-worker _cel_inbox read --workspace demo >/dev/null 2>&1
  ino="$(stat -c %i "$f")"
  flock "$f" sleep 2 & local reader=$!
  sleep 0.3
  _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=widget-lane-a _cel_inbox prune --workspace demo --apply >"$T/prune" 2>&1 & local pruner=$!
  sleep 0.3
  ( _old _inbox_send widget-lane-a "sent during the prune" --from w1 --workspace demo >/dev/null 2>&1 ) & local sender=$!
  sleep 0.3
  before="$(cat "$T/prune")"
  wait "$reader" "$pruner" "$sender"
  assert_eq "$before" "" || { echo "prune did not wait for the reader"; return 1; }
  assert_contains "$(cat "$T/prune")" "archived 1 message(s)" || return 1
  assert_eq "$(stat -c %i "$f")" "$ino" || { echo "prune replaced the mailbox"; return 1; }
  [[ "$(cat "$CEL_INBOX_DIR/demo.generation" 2>/dev/null)" =~ ^[1-9][0-9]*$ ]] || { echo "prune did not move the generation"; return 1; }
  assert_eq "$(jq -r .to "$CEL_INBOX_DIR/demo.archive.jsonl")" gone-worker || return 1
  assert_contains "$(_old inbox_unread_json demo widget-lane-a | jq -r .message)" "sent during the prune" || return 1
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
# path takes the lock next: the old append, a send, or the new append.
test_conformance_a_journal_left_behind_is_finished_by_either_side() {
  _conf_journal
  _old _inbox_append "$CEL_INBOX_DIR/demo.jsonl" '{"id":"1999999999000000001","to":"root","kind":"status","message":"bash"}'
  _conf_journal_done || return 1
  rm -rf "$T"
  _conf_journal
  _cel_inbox send root "rust" --kind escalation --workspace demo >/dev/null 2>&1
  _conf_journal_done || return 1
  rm -rf "$T"
  _conf_journal
  printf '%s\n' '{"id":"1999999999000000001","to":"root","kind":"status","message":"append"}' | _cel_inbox append --workspace demo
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
  rc=0; _old _inbox_append "$CEL_INBOX_DIR/demo.jsonl" '{"id":"1999999999000000001","to":"root","kind":"status","message":"bash"}' 2>/dev/null || rc=$?
  [ "$rc" -ne 0 ] || { echo "bash appended past a journal it could not finish"; return 1; }
  cmp -s "$T/before" "$CEL_INBOX_DIR/demo.jsonl" || { echo "bash changed the mailbox"; return 1; }
  [ -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "bash dropped the journal"; return 1; }
  rc=0; _cel_inbox send root "rust" --kind escalation --workspace demo >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "rust sent past a journal it could not finish"; return 1; }
  cmp -s "$T/before" "$CEL_INBOX_DIR/demo.jsonl" || { echo "rust changed the mailbox"; return 1; }
  [ -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "rust dropped the journal"; return 1; }
  rc=0; printf '%s\n' '{"id":"1999999999000000001","to":"root","kind":"status","message":"append"}' \
    | _cel_inbox append --workspace demo >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "append filed past a journal it could not finish"; return 1; }
  cmp -s "$T/before" "$CEL_INBOX_DIR/demo.jsonl" || { echo "append changed the mailbox"; return 1; }
  [ -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "append dropped the journal"; return 1; }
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
  _old _inbox_append "$CEL_INBOX_DIR/demo.jsonl" '{"id":"1999999999000000001","to":"root","kind":"status","message":"bash"}'
  want="$(_conf_state)"
  assert_contains "$want" '"legacy_to":"'"$LEGACY"'"' || return 1
  assert_contains "$want" "#merged $LEGACY" || return 1
  rm -rf "$T"
  for stage in pending file-partial file cursor-1 cursors; do
    _conf_premigrate
    rc=0; _conf_migrate "$stage" || rc=$?
    assert_eq "$rc" 99 || { echo "stage $stage did not die"; return 1; }
    [ -e "$CEL_INBOX_DIR/demo.migrate.pending" ] || { echo "stage $stage left no journal"; return 1; }
    _old _inbox_append "$CEL_INBOX_DIR/demo.jsonl" '{"id":"1999999999000000001","to":"root","kind":"status","message":"bash"}'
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
# <i>: one writer of four kinds, by i mod 4 - what bash libraries mailed and
# filed through before (the old send and append) and through now (`cel inbox
# send` and `append`). An appended record carries an id of its own making,
# as `cel decide`'s do.
_conf_write_either() {
  local rec; rec="$(printf '{"id":"1999999999%09d","to":"widget-lane-a","from":"a%s","kind":"status","message":"%%s %s"}' "$1" "$1" "$1")"
  case $(( $1 % 4 )) in
    0) _old _inbox_send widget-lane-a "old send $1" --from "w$1" --workspace demo >/dev/null 2>&1 ;;
    1) _cel_inbox send widget-lane-a "new send $1" --from "w$1" --workspace demo >/dev/null 2>&1 ;;
    2) _old _inbox_append "$CEL_INBOX_DIR/demo.jsonl" "$(printf "$rec" "old append")" ;;
    3) printf "$rec\n" "new append" | _cel_inbox append --workspace demo ;;
  esac
}

# Old and new writers released together, through both the inbox's send and a
# caller's own append, lose nothing and double nothing: every line parses,
# every writer's record is there exactly once, every id is unique and
# fixed-width, and the old and new counts agree.
test_conformance_mixed_writers_under_a_barrier_lose_nothing() {
  _conf_box /dev/null
  _conf_barrier_run 24 _conf_write_either
  local f="$CEL_INBOX_DIR/demo.jsonl" i want=""
  for i in $(seq 1 24); do
    case $(( i % 4 )) in 0) want+="old send $i"$'\n' ;; 1) want+="new send $i"$'\n' ;; 2) want+="old append $i"$'\n' ;; 3) want+="new append $i"$'\n' ;; esac
  done
  assert_eq "$(wc -l < "$f" | tr -d ' ')" 24 || return 1
  assert_eq "$(jq -r .message "$f" | sort)" "$(printf '%s' "$want" | sort)" || { echo "a record is missing or doubled"; return 1; }
  assert_eq "$(jq -r .id "$f" | grep -cE '^[0-9]{19}$')" 24 || return 1
  assert_eq "$(jq -r .id "$f" | sort -u | wc -l | tr -d ' ')" 24 || return 1
  assert_eq "$(CEL_INBOX_ME=widget-lane-a _cel_inbox count --workspace demo)" 24 || return 1
  assert_eq "$(CEL_INBOX_ME=widget-lane-a _old _inbox_count_one demo widget-lane-a)" 24 || return 1
  rm -rf "$T"
}

_conf_same_condition() { # <i>: one condition, said by bash and Rust at once
  if [ $(( $1 % 2 )) -eq 1 ]; then
    _old _inbox_send root "still down ($1)" --kind blocked --from steward --fp db-down --workspace demo >/dev/null 2>&1
  else
    _cel_inbox send root "still down ($1)" --kind blocked --from steward --fp db-down --workspace demo >/dev/null 2>&1
  fi
}

# One condition said by both sides at once opens one item: the lookup and
# the append hold one lock, whichever side holds it.
test_conformance_mixed_writers_of_one_condition_open_one_item() {
  _conf_box /dev/null
  _conf_barrier_run 12 _conf_same_condition
  assert_eq "$(_old _inbox_open_fp_ids demo db-down steward root | grep -c .)" 1 || return 1
  assert_eq "$(_cel_inbox open --fp db-down --from steward --for root --workspace demo | grep -c .)" 1 || return 1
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
  CEL_INBOX_ME=gone-worker _cel_inbox read --workspace demo >/dev/null 2>&1
  sleep 60 & local parent=$!
  CEL_INBOX_ME=root CEL_INBOX_NOTIFY=0 _cel_inbox watch --for root --workspace demo --parent "$parent" > "$T/watch" 2>&1 &
  local w=$! slow=()
  command -v strace >/dev/null 2>&1 \
    && slow=(strace -f -qq -o /dev/null -e trace=pwrite64 -e inject=pwrite64:delay_enter=800000)
  sleep 1
  _INBOX_ROSTER_OK=1 _INBOX_ROSTER_HELD=widget-lane-a "${slow[@]}" "$CEL_ROOT/bin/cel" inbox prune --workspace demo --apply >/dev/null 2>&1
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
    old="$(_old inbox_unread_json demo "$who" | _conf_fingerprint)"
    new="$(CEL_INBOX_ME=monitor _cel_inbox count --json --for "$who" --workspace demo | jq -c '.items[]' | _conf_fingerprint)"
    assert_eq "$new" "$old" || { echo "fingerprints differ for $who"; return 1; }
  done
  assert_eq "$(_old inbox_unread_json demo nobody | grep -c . || true)" "2" || return 1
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
  out="$(_old _inbox_send celestial-disk-cleanup "disk is low" --from steward --workspace demo 2>"$T/err.bash")"
  assert_eq "$(od -c "$T/err")" "$(od -c "$T/err.bash")" || return 1
  id="$(_cel_inbox send root "held" --kind blocked --from steward --fp disk-low --workspace demo 2>/dev/null)"
  out="$(_cel_inbox send root "held again" --kind blocked --from steward --fp disk-low --workspace demo 2>"$T/err")"
  assert_eq "$(cat "$T/err")" "${ok}rolled up into $id for root in demo, mailbox $CEL_INBOX_DIR/demo.jsonl" || return 1
  assert_eq "$out" "$id" || return 1
  rm -rf "$T"
}
