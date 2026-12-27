# shellcheck shell=bash
# THE STORE (docs/inbox.md): `cel store import|verify|export` on a made-up
# inbox with the odd shapes of the design's section 0 - ids that repeat and step
# back in time, an item resolved twice, a blank line and a `null` line, and a
# cursor with and without its final newline. Names are made up (ana, alpha,
# widget). Nothing here reads or writes the box's own inbox folder: the box's
# folder is named by XDG_DATA_HOME, which each test points at a folder of its own.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install

_store() { "$CEL_ROOT/bin/cel" store "$@"; }
# switch and reconcile are core's (or a person's): a test that moves mail runs as core
_store_core() { CEL_ROLE=core "$CEL_ROOT/bin/cel" store "$@"; }

# The fixture folder of files: F. Each test gets its own copy.
_store_fixture() { # -> F
  F="$(mktemp -d)"
  cat >"$F/widget.jsonl" <<'JSONL'
{"id":"1700000000000000005","ts":"2026-12-01T10:00:00+11:00","to":"ana","from":"steward","kind":"status","message":"first, id 5"}
{"id":"1700000000000000003","ts":"2026-12-01T10:01:00+11:00","to":"ana","from":"steward","kind":"status","message":"id 3 steps back"}

null
{"id":"1700000000000000005","ts":"2026-12-01T10:02:00+11:00","to":"ana","from":"steward","kind":"status","message":"id 5 again"}
{"id":"1700000000000000007","ts":"2026-12-01T10:03:00+11:00","to":"all","from":"steward","kind":"decision","message":"approve the widget?"}
{"id":"1700000000000000008","ts":"2026-12-01T10:04:00+11:00","to":"ana","from":"alpha","kind":"resolution","ref":"1700000000000000007","by":"ana","message":"resolved by ana"}
{"id":"1700000000000000009","ts":"2026-12-01T10:05:00+11:00","to":"ana","from":"alpha","kind":"resolution","ref":"1700000000000000007","by":"dashboard","message":"resolved by dashboard"}
JSONL
  printf '{"id":"1700000000000000001","ts":"2026-11-30T09:00:00+11:00","to":"ana","from":"alpha","kind":"status","message":"archived once"}\n' >"$F/widget.archive.jsonl"
  printf '1700000000000000004' >"$F/widget.ana.cursor"
  printf '1700000000000000006\n1700000000000000003\n#merged old-name\n' >"$F/widget.ana.ops.cursor"
  printf '{"id":"1700000000000000002","ts":"2026-12-02T09:00:00+11:00","to":"bo","from":"steward","kind":"status","message":"a second mailbox"}\n' >"$F/alpha.jsonl"
}

# The verbs that move mail are core's and the owner's: an agent is refused by the verb itself, the test cel
# decide uses to tell an agent from a person, and the workspace's mail is left as it was (not sealed).
test_store_verbs_that_move_mail_refuse_an_agent_and_leave_the_files() {
  _store_fixture
  local I verb rc out mode
  I="$(_store_box)"
  cp "$F/widget.jsonl" "$I/widget.jsonl"
  mode="$(stat -c %a "$I/widget.jsonl")"
  for verb in switch back reconcile copy restore; do
    rc=0
    out="$(CEL_ROLE=solo "$CEL_ROOT/bin/cel" store "$verb" widget 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { rm -rf "$F" "$I"; return 1; }
    assert_contains "$out" "refused - only core and the owner move a workspace's mail" || { echo "$out"; rm -rf "$F" "$I"; return 1; }
  done
  assert_eq "$(stat -c %a "$I/widget.jsonl")" "$mode" || { rm -rf "$F" "$I"; return 1; }
  # what is known of the copies moves nothing: anyone may read it, and files that hold their mail have none
  assert_eq "$(CEL_ROLE=solo "$CEL_ROOT/bin/cel" store copies widget 2>&1; echo $?)" 0 || { rm -rf "$F" "$I"; return 1; }
  rm -rf "$F" "$I"
}

# Every file of a folder as `<sha256>  <name>`, sorted: the folder's bytes.
_store_sums() { ( cd "$1" && for f in *; do [ -f "$f" ] && sha256sum "$f"; done ) | sort; }

test_store_verify_says_identical_on_the_odd_fixture() {
  _store_fixture
  local S out rc=0; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { echo "import failed" >&2; return 1; }
  out="$(_store verify --from "$F" --to "$S")" || rc=$?
  assert_eq "$rc" 0 || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "widget: 6 records, 1 archive, 2 cursors - identical" || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "total: 2 mailboxes" || { rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

test_store_round_trip_is_byte_identical() {
  _store_fixture
  local S E; S="$(mktemp -d)"; E="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || return 1
  _store export --from "$S" --to "$E" >/dev/null || return 1
  assert_eq "$(_store_sums "$E")" "$(_store_sums "$F")" || { rm -rf "$F" "$S" "$E"; return 1; }
  rm -rf "$F" "$S" "$E"
}

# The exported folder is read by today's reader with the same answers as the
# original: count, open and a look at every reader, byte for byte.
test_store_export_is_read_by_cel_inbox_with_the_same_answers() {
  _store_fixture
  local S E a b; S="$(mktemp -d)"; E="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || return 1
  _store export --from "$S" --to "$E" >/dev/null || return 1
  for who in ana bo; do
    a="$(CEL_INBOX_DIR="$F" "$CEL_ROOT/bin/cel" inbox count --for "$who" --workspace widget --json; CEL_INBOX_DIR="$F" "$CEL_ROOT/bin/cel" inbox open --for "$who" --workspace widget --json; CEL_INBOX_DIR="$F" "$CEL_ROOT/bin/cel" inbox read --for "$who" --workspace widget --all)"
    b="$(CEL_INBOX_DIR="$E" "$CEL_ROOT/bin/cel" inbox count --for "$who" --workspace widget --json; CEL_INBOX_DIR="$E" "$CEL_ROOT/bin/cel" inbox open --for "$who" --workspace widget --json; CEL_INBOX_DIR="$E" "$CEL_ROOT/bin/cel" inbox read --for "$who" --workspace widget --all)"
    assert_eq "$b" "$a" || { rm -rf "$F" "$S" "$E"; return 1; }
  done
  rm -rf "$F" "$S" "$E"
}

# Importing again: an unchanged folder is unchanged, a file that grew gets only its new lines, and a file that was
# rewritten is imported again whole, replacing what the store held for it.
test_store_import_again_skips_unchanged_and_takes_the_tail() {
  _store_fixture
  local S out; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { rm -rf "$F" "$S"; return 1; }
  out="$(_store import --from "$F" --to "$S")"
  assert_contains "$out" "widget: 6 records, 1 archive, 2 cursors - unchanged" || { rm -rf "$F" "$S"; return 1; }
  printf '%s\n' '{"id":"1700000000000000010","ts":"2026-12-02T10:00:00+11:00","to":"ana","from":"steward","kind":"status","message":"grew"}' >>"$F/widget.jsonl"
  out="$(_store import --from "$F" --to "$S")"
  assert_contains "$out" "widget: 7 records, 1 archive, 2 cursors - took its 1 new line" || { rm -rf "$F" "$S"; return 1; }
  out="$(_store verify --from "$F" --to "$S")" || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "widget: 7 records, 1 archive, 2 cursors - identical" || { rm -rf "$F" "$S"; return 1; }
  head -n 3 "$F/widget.jsonl" >"$F/widget.tmp" && mv "$F/widget.tmp" "$F/widget.jsonl"
  out="$(_store import --from "$F" --to "$S")"
  assert_contains "$out" "widget: 2 records, 1 archive, 2 cursors - imported" || { rm -rf "$F" "$S"; return 1; }
  out="$(_store verify --from "$F" --to "$S")" || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "widget: 2 records" || { rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# A mailbox or an archive whose file went away stays in the store until --replace names its workspace; then it leaves,
# and the same file coming back is taken whole: what the store remembers of an earlier import must not make it skip it.
test_store_import_takes_back_a_mailbox_that_went_away() {
  _store_fixture
  local S out; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { rm -rf "$F" "$S"; return 1; }
  local away f kept went went_also back back_also
  away="$(mktemp -d)"
  for f in widget.jsonl widget.archive.jsonl; do
    kept="its mailbox file is gone and the store holds 8 lines of it - not imported"
    went="0 records, 1 archive, 2 cursors" went_also="removed its mailbox (its file is gone)"
    back="6 records, 1 archive, 2 cursors" back_also="imported its mailbox"
    if [ "$f" = widget.archive.jsonl ]; then
      kept="its archive file is gone and the store holds 1 lines of it - not imported"
      went="6 records, 0 archive, 2 cursors" went_also="removed its archive (its file is gone)"
      back="6 records, 1 archive, 2 cursors" back_also="imported its archive"
    fi
    mv "$F/$f" "$away/"
    out="$(_store import --from "$F" --to "$S" 2>&1)" && { echo "import dropped $f unasked: $out"; rm -rf "$F" "$S" "$away"; return 1; }
    assert_contains "$out" "widget: $kept" || { rm -rf "$F" "$S" "$away"; return 1; }
    assert_contains "$out" "alpha: 1 records" || { rm -rf "$F" "$S" "$away"; return 1; }
    out="$(_store import --from "$F" --to "$S" --replace widget)"
    assert_contains "$out" "widget: $went" && assert_contains "$out" "$went_also" || { rm -rf "$F" "$S" "$away"; return 1; }
    out="$(_store verify --from "$F" --to "$S")" || { echo "after $f went: $out"; rm -rf "$F" "$S" "$away"; return 1; }
    mv "$away/$f" "$F/"
    out="$(_store import --from "$F" --to "$S")"
    assert_contains "$out" "widget: $back" && assert_contains "$out" "$back_also" || { rm -rf "$F" "$S" "$away"; return 1; }
    out="$(_store verify --from "$F" --to "$S")" || { echo "after $f came back: $out"; rm -rf "$F" "$S" "$away"; return 1; }
    assert_contains "$out" "widget: 6 records, 1 archive, 2 cursors - identical" || { rm -rf "$F" "$S" "$away"; return 1; }
  done
  mv "$F/widget.jsonl" "$F/widget.archive.jsonl" "$away/"
  out="$(_store import --from "$F" --to "$S" 2>&1)" && { echo "import passed over a mailbox that left: $out"; rm -rf "$F" "$S" "$away"; return 1; }
  out="$(_store verify --from "$F" --to "$S" 2>&1)" && { echo "verify passed over it: $out"; rm -rf "$F" "$S" "$away"; return 1; }
  assert_contains "$out" "widget: the store holds a mailbox that the files do not" || { rm -rf "$F" "$S" "$away"; return 1; }
  rm -rf "$F" "$S" "$away"
}

# A changed record is found by verify, which names the line and the field.
test_store_verify_names_a_changed_record() {
  _store_fixture
  local S out rc=0; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || return 1
  sed -i '2s/id 3 steps back/id 3 was changed/' "$F/widget.jsonl"
  out="$(_store verify --from "$F" --to "$S" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "DIFFERENT widget: line 2 differs in its text" || { rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# A corrupt line refuses its own mailbox, names the line, and the others import.
test_store_refuses_a_corrupt_mailbox_and_imports_the_rest() {
  _store_fixture
  local S out rc=0; S="$(mktemp -d)"
  printf '{"id":"1700000000000000010","to":"bo","kind":"status"}\n{not json\n' >"$F/gamma.jsonl"
  out="$(_store import --from "$F" --to "$S" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "gamma.jsonl: line 2" || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "widget: 6 records" || { rm -rf "$F" "$S"; return 1; }
  [ -e "$S/widget.db" ] && [ -e "$S/alpha.db" ] || { echo "the store files were not made for the other workspaces" >&2; rm -rf "$F" "$S"; return 1; }
  [ ! -e "$S/gamma.db" ] || { echo "a refused workspace got a store file" >&2; rm -rf "$F" "$S"; return 1; }
  out="$(_store verify --from "$F" --to "$S" 2>&1)" || rc=$?
  assert_contains "$out" "DIFFERENT gamma: the mailbox is in the files but not in the store" || { rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# Import, verify and export never change a source file or add one to its folder.
test_store_never_changes_the_source_folder() {
  _store_fixture
  local S E before after; S="$(mktemp -d)"; E="$(mktemp -d)"
  before="$(_store_sums "$F")"; ls -A "$F" >"$F.before"
  _store import --from "$F" --to "$S" >/dev/null || return 1
  _store verify --from "$F" --to "$S" >/dev/null || return 1
  after="$(_store_sums "$F")"; ls -A "$F" >"$F.after"
  assert_eq "$after" "$before" || { rm -rf "$F" "$S" "$E" "$F.before" "$F.after"; return 1; }
  assert_eq "$(cat "$F.after")" "$(cat "$F.before")" || { rm -rf "$F" "$S" "$E" "$F.before" "$F.after"; return 1; }
  rm -rf "$F" "$S" "$E" "$F.before" "$F.after"
}

# The box's own inbox folder (named by XDG_DATA_HOME here) is refused unless
# it is named with --from, import needs an explicit --to for it, and nothing
# is written into it.
test_store_refuses_the_box_folder_unless_named() {
  _store_fixture
  # The box's own folder is the one this test's data home names (the runtime lives there too, so the
  # variable stays as the suite set it); nothing else in it is touched. Without the suite's own data home
  # that folder would be the real box's, so the test refuses to run.
  [ -n "${XDG_DATA_HOME:-}" ] && [ -d "$XDG_DATA_HOME" ] || { echo "no data home of the suite's own: not touching the box's folder" >&2; rm -rf "$F"; return 1; }
  local T real rc=0 out; T="$(mktemp -d)"; real="$XDG_DATA_HOME/cel/inbox"
  mkdir -p "$real" && cp "$F/widget.jsonl" "$real/"
  out="$(_store import 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$T" "$real"; return 1; }
  assert_contains "$out" "name it with --from" || { rm -rf "$F" "$T" "$real"; return 1; }
  rc=0; out="$(_store import --from "$real" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$T" "$real"; return 1; }
  assert_contains "$out" "needs an explicit --to" || { rm -rf "$F" "$T" "$real"; return 1; }
  rc=0; out="$(_store export --from "$T" --to "$real" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$T" "$real"; return 1; }
  [ ! -e "$real/widget.db" ] || { echo "a store was made in the box's folder" >&2; rm -rf "$F" "$T" "$real"; return 1; }
  assert_eq "$(ls -A "$real")" "widget.jsonl" || { rm -rf "$F" "$T" "$real"; return 1; }
  rm -rf "$F" "$T" "$real"
}

# The store files and their write-ahead logs are owner-only.
test_store_file_is_owner_only() {
  _store_fixture
  local S; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || return 1
  assert_eq "$(stat -c %a "$S/widget.db")" 600 || { rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# One store file per workspace: each workspace's mail is <ws>.db, and no single cel.db is made.
test_store_makes_one_file_per_workspace() {
  _store_fixture
  local S; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { rm -rf "$F" "$S"; return 1; }
  assert_eq "$(ls "$S" | grep '\.db$' | tr '\n' ' ')" "alpha.db widget.db " || { rm -rf "$F" "$S"; return 1; }
  [ ! -e "$S/cel.db" ] || { echo "a single cel.db was made" >&2; rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# verify checks every workspace: the one that differs is named, the others are still checked, and the total says how many differ.
test_store_verify_checks_every_workspace_and_names_the_one_that_differs() {
  _store_fixture
  local S out rc=0; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { rm -rf "$F" "$S"; return 1; }
  sed -i '2s/id 3 steps back/id 3 was changed/' "$F/widget.jsonl"
  out="$(_store verify --from "$F" --to "$S" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "DIFFERENT widget: line 2 differs in its text" || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "alpha: 1 records" || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "total: 2 workspaces checked, 1 different" || { rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# --workspace limits each verb to the workspaces named; an unknown name is refused and nothing is done.
test_store_workspace_flag_limits_each_verb_and_refuses_an_unknown_one() {
  _store_fixture
  local S E out rc=0 before; S="$(mktemp -d)"; E="$(mktemp -d)"
  _store import --from "$F" --to "$S" --workspace alpha >/dev/null || { rm -rf "$F" "$S" "$E"; return 1; }
  assert_eq "$(ls "$S" | grep '\.db$' | tr '\n' ' ')" "alpha.db " || { rm -rf "$F" "$S" "$E"; return 1; }
  before="$(ls -A "$S")"
  out="$(_store import --from "$F" --to "$S" --workspace nobody 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$S" "$E"; return 1; }
  assert_contains "$out" "neither the files nor the store know that workspace" || { rm -rf "$F" "$S" "$E"; return 1; }
  assert_eq "$(ls -A "$S")" "$before" || { rm -rf "$F" "$S" "$E"; return 1; }
  out="$(_store verify --from "$F" --to "$S" --workspace alpha)" || { rm -rf "$F" "$S" "$E"; return 1; }
  assert_contains "$out" "total: 1 mailboxes" || { rm -rf "$F" "$S" "$E"; return 1; }
  _store export --from "$S" --to "$E" --workspace alpha >/dev/null || { rm -rf "$F" "$S" "$E"; return 1; }
  assert_eq "$(ls -A "$E")" "alpha.jsonl" || { rm -rf "$F" "$S" "$E"; return 1; }
  rm -rf "$F" "$S" "$E"
}

# A damaged store file refuses its own workspace, named; the others are still verified, exported and read.
test_store_damaged_file_refuses_its_workspace_alone_and_names_it() {
  _store_fixture
  local S E out rc=0; S="$(mktemp -d)"; E="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { rm -rf "$F" "$S" "$E"; return 1; }
  rm -f "$S"/alpha.db-*   # its log still holds every page: with it, the mail would be read whole
  printf 'this is text, not a store\n' >"$S/alpha.db"
  out="$(_store verify --from "$F" --to "$S" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { rm -rf "$F" "$S" "$E"; return 1; }
  rc=0; out="$(_store verify --from "$F" --to "$S" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$S" "$E"; return 1; }
  assert_contains "$out" "DIFFERENT alpha:" || { rm -rf "$F" "$S" "$E"; return 1; }
  assert_contains "$out" "alpha.db" || { rm -rf "$F" "$S" "$E"; return 1; }
  assert_contains "$out" "widget: 6 records" || { rm -rf "$F" "$S" "$E"; return 1; }
  rc=0; out="$(_store export --from "$S" --to "$E" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$S" "$E"; return 1; }
  [ -e "$E/widget.jsonl" ] && [ ! -e "$E/alpha.jsonl" ] || { echo "export did not write the other workspace alone" >&2; rm -rf "$F" "$S" "$E"; return 1; }
  rm -rf "$F" "$S" "$E"
}

# verify reads: a workspace that has files but no store file is reported, and no store file is made for it.
test_store_verify_makes_no_file_for_a_workspace_with_none() {
  _store_fixture
  local S out rc=0 before; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" --workspace widget >/dev/null || { rm -rf "$F" "$S"; return 1; }
  before="$(ls -A "$S")"
  out="$(_store verify --from "$F" --to "$S" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "alpha: the mailbox is in the files but not in the store" || { rm -rf "$F" "$S"; return 1; }
  assert_eq "$(ls -A "$S")" "$before" || { rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# A store file copied or renamed by hand is refused, and the error names both workspaces.
test_store_file_copied_by_hand_is_refused_naming_both() {
  _store_fixture
  local S out rc=0; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { rm -rf "$F" "$S"; return 1; }
  cp "$S/widget.db" "$S/gamma.db"
  out="$(_store verify --from "$F" --to "$S" --workspace gamma 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "gamma.db" || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "this file is workspace 'widget', not 'gamma'" || { rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# The box's own folder, for the commands that switch: each test has its own XDG_DATA_HOME.
_store_box() { mkdir -p "$XDG_DATA_HOME/cel/inbox" && printf '%s' "$XDG_DATA_HOME/cel/inbox"; }

# watch and wait of a name nobody holds make nothing, in the files or the store.
test_store_watch_and_wait_create_nothing_for_an_unknown_name() {
  local I rc=0; I="$(_store_box)"
  /usr/bin/timeout 1 "$CEL_ROOT/bin/cel" inbox watch --for ana --workspace nope >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 124 || return 1
  rc=0; CEL_INBOX_WAIT_MAX=0.3 "$CEL_ROOT/bin/cel" inbox wait --for ana --workspace nope >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 3 || return 1
  assert_eq "$(ls -A "$I")" "" || return 1
}

# A sealed mailbox with no store is refused: watch prints nothing for its first second, prints none of the old mail,
# and makes no store. (b279: a trouble is said only once it has lasted a minute,
# see inbox.test.sh), prints no old mail, and writes nothing into the folder.
test_store_watch_of_a_refused_workspace_is_silent_until_its_trouble_lasts_and_prints_no_old_mail() {
  local I out outf; I="$(_store_box)"; outf="$(mktemp)"
  printf '%s\n' '{"id":"1700000000000000001","ts":"2026-12-01T10:00:00+11:00","to":"ana","from":"steward","kind":"blocked","message":"old mail"}' >"$I/nope.jsonl"
  chmod 0444 "$I/nope.jsonl"
  /usr/bin/timeout 1 "$CEL_ROOT/bin/cel" inbox watch --for ana --workspace nope >"$outf" 2>&1 || true
  out="$(cat "$outf")"; rm -f "$outf"
  assert_eq "$out" "" || return 1
  assert_eq "$(ls -A "$I")" "nope.jsonl" || return 1
}

# A watch of a workspace whose store is damaged waits: asking opens the store and closes it, which wakes the watch, and
# that wake must not ask again (b277). Processor time over two seconds, of 200 ticks.
test_store_watch_of_a_damaged_store_does_not_wake_itself() {
  local I w a b; I="$(_store_box)"
  printf '%s\n' '{"id":"1700000000000000001","ts":"2026-12-01T10:00:00+11:00","to":"ana","from":"steward","kind":"blocked","message":"old mail"}' >"$I/nope.jsonl"
  chmod 0444 "$I/nope.jsonl"
  printf 'not a database at all, whatever its name says' > "$I/nope.db"
  "$CEL_ROOT/bin/cel" inbox watch --for ana --workspace nope >"$I/../watch.out" 2>/dev/null &
  w=$!
  sleep 1.5; a="$(awk '{print $14 + $15}' "/proc/$w/stat")"
  sleep 2; b="$(awk '{print $14 + $15}' "/proc/$w/stat")"
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null || true
  [ -n "$a" ] && [ -n "$b" ] || { echo "the watch did not stay up"; return 1; }
  [ "$((b - a))" -le 20 ] || { echo "a watch that waits used $((b - a)) ticks of 200"; return 1; }
  assert_eq "$(cat "$I/../watch.out")" ""
}

# The switch prints what it read, its verify lines and its time, and the switched mailbox is kept only in the store.
test_store_switch_prints_its_verify_lines_and_time_and_then_cel_reads_the_store() {
  _store_fixture
  local I out; I="$(_store_box)"
  cp "$F/widget.jsonl" "$I/widget.jsonl"
  out="$(_store_core switch widget)" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "widget: 6 records" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "identical" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "switched in " || { rm -rf "$F"; return 1; }
  local closed; closed="$(stat -c '%s %y %i %a' "$I/widget.jsonl")" # size, time of the last write, inode, mode
  assert_eq "${closed##* }" 0 || { rm -rf "$F"; return 1; }
  "$CEL_ROOT/bin/cel" inbox send ana "only in the store" --from steward --workspace widget >/dev/null || { rm -rf "$F"; return 1; }
  out="$("$CEL_ROOT/bin/cel" inbox read --for ana --workspace widget --all)" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "only in the store" || { rm -rf "$F"; return 1; }
  assert_eq "$(stat -c '%s %y %i %a' "$I/widget.jsonl")" "$closed" "a send and a read leave the closed file alone" || { rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# A switched mailbox is closed (mode 000): a script that reads the file itself is refused, and cel reads the mail through its store.
test_store_a_switched_mailbox_is_closed_and_a_direct_read_is_refused() {
  _store_fixture
  local I out; I="$(_store_box)"
  cp "$F/widget.jsonl" "$I/widget.jsonl"
  _store_core switch widget >/dev/null || { rm -rf "$F"; return 1; }
  assert_eq "$(stat -c %a "$I/widget.jsonl")" 0 || { rm -rf "$F"; return 1; }
  if [ "$(id -u)" = 0 ]; then
    echo "(root reads a closed file whatever its mode: the direct read is not asked)"
  elif cat "$I/widget.jsonl" >/dev/null 2>&1; then
    echo "a script read the closed mailbox"; rm -rf "$F"; return 1
  fi
  out="$("$CEL_ROOT/bin/cel" inbox export --workspace widget 2>/dev/null)" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "first, id 5" || { rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# A late writer's line, appended through a descriptor it opened before the seal, is taken once; the next reconcile says none.
test_store_a_late_line_is_taken_once_and_said_once() {
  _store_fixture
  local I out; I="$(_store_box)"
  cp "$F/widget.jsonl" "$I/widget.jsonl"
  exec 7>>"$I/widget.jsonl"
  _store_core switch widget >/dev/null || { exec 7>&-; rm -rf "$F"; return 1; }
  printf '%s\n' '{"id":"1700000000000000042","ts":"2026-12-02T10:00:00+11:00","to":"ana","from":"late","kind":"status","message":"a late writer"}' >&7
  exec 7>&-
  out="$(_store_core reconcile widget)" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "took 1 late line" || { rm -rf "$F"; return 1; }
  out="$(_store_core reconcile widget)" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "no late lines - nothing taken" || { rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# A switched workspace is verified against what its switch sealed. The fixture is switched into the box folder I, its
# files beside it: F is the fixture's folder. The store is then damaged by one statement, python doing the store's own write.
_store_switched_box() {
  _store_fixture
  I="$(_store_box)"
  cp "$F"/widget.* "$I/"
  _store_core switch widget >/dev/null
}

_store_db() { # one statement on the box's store file of widget
  python3 -c 'import sqlite3, sys
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute(sys.argv[2])' "$I/widget.db" "$1"
}

# Mail that came since the switch is whole: the command exits 0 and says how many records of the switch are identical.
test_store_verify_of_a_switched_workspace_with_mail_since_is_whole() {
  _store_switched_box || { rm -rf "$F"; return 1; }
  "$CEL_ROOT/bin/cel" inbox send ana "came since" --from steward --workspace widget >/dev/null || { rm -rf "$F"; return 1; }
  "$CEL_ROOT/bin/cel" inbox send bo "came since too" --from steward --workspace widget >/dev/null || { rm -rf "$F"; return 1; }
  local out rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "widget: the 7 records of the switch are identical, 2 came since; 2 cursors, none behind their place" || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "total: 1 mailboxes, 7 records, 2 cursors - identical" || { echo "$out"; rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# A reader's place moved forward and a mail resolved since the switch are not differences.
test_store_verify_of_a_switched_workspace_with_a_read_and_a_resolution_since_is_whole() {
  _store_switched_box || { rm -rf "$F"; return 1; }
  "$CEL_ROOT/bin/cel" inbox read --for ana --workspace widget >/dev/null || { rm -rf "$F"; return 1; }
  _store_db "INSERT INTO mail (off, raw, rec, nl) SELECT (SELECT off + length(CAST(raw AS BLOB)) + nl FROM mail ORDER BY seq DESC LIMIT 1), '{\"id\":\"1700000000000000050\",\"ts\":\"2026-12-02T12:00:00+11:00\",\"to\":\"ana\",\"from\":\"steward\",\"kind\":\"decision\",\"message\":\"approve the gizmo?\"}', 1, 1" || { rm -rf "$F"; return 1; }
  "$CEL_ROOT/bin/cel" inbox resolve 1700000000000000050 --by ana --workspace widget >/dev/null || { rm -rf "$F"; return 1; }
  local out rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$F"; return 1; }
  # the read gave its reader a place of its own since the switch: a reader that came since, not a difference
  assert_contains "$out" "widget: the 7 records of the switch are identical, 2 came since; 3 cursors, none behind their place" || { echo "$out"; rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# A record of before the switch that the store changed, lost or doubled is DIFFERENT, and the command exits 1.
test_store_verify_of_a_switched_workspace_names_a_changed_record() {
  _store_switched_box || { rm -rf "$F"; return 1; }
  _store_db "UPDATE mail SET raw = replace(raw, 'id 3 steps back', 'id 3 was changed') WHERE raw LIKE '%steps back%'" || { rm -rf "$F"; return 1; }
  local out rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "DIFFERENT widget: a record of before the switch is changed in the store: the files have" || { echo "$out"; rm -rf "$F"; return 1; }
  rm -rf "$F"
}

test_store_verify_of_a_switched_workspace_names_a_missing_record() {
  _store_switched_box || { rm -rf "$F"; return 1; }
  _store_db "DELETE FROM mail WHERE raw LIKE '%steps back%'" || { rm -rf "$F"; return 1; }
  local out rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "DIFFERENT widget: a record of before the switch is missing from the store" || { echo "$out"; rm -rf "$F"; return 1; }
  rm -rf "$F"
}

test_store_verify_of_a_switched_workspace_names_a_doubled_record() {
  _store_switched_box || { rm -rf "$F"; return 1; }
  _store_db "INSERT INTO mail (off, raw, rec, nl) SELECT (SELECT off + length(CAST(raw AS BLOB)) + nl FROM mail ORDER BY seq DESC LIMIT 1), raw, rec, nl FROM mail WHERE raw LIKE '%steps back%'" || { rm -rf "$F"; return 1; }
  local out rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "DIFFERENT widget: a record of before the switch is doubled in the store" || { echo "$out"; rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# A reader's place that went back is DIFFERENT; one the store lost is too.
test_store_verify_of_a_switched_workspace_names_a_position_gone_back_or_lost() {
  _store_switched_box || { rm -rf "$F"; return 1; }
  _store_db "UPDATE cursor SET body = '1700000000000000003' WHERE name = 'ana'" || { rm -rf "$F"; return 1; }
  local out rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "DIFFERENT widget: cursor ana went back" || { echo "$out"; rm -rf "$F"; return 1; }
  _store_db "DELETE FROM cursor WHERE name = 'ana'" || { rm -rf "$F"; return 1; }
  rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "DIFFERENT widget: cursor ana is in the files but not in the store" || { echo "$out"; rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# A late writer's line, written after the seal, is DIFFERENT until reconcile takes it, and then the workspace is whole.
test_store_verify_of_a_switched_workspace_is_different_for_a_late_line_until_reconcile_takes_it() {
  _store_fixture
  I="$(_store_box)"
  cp "$F"/widget.* "$I/"
  exec 7>>"$I/widget.jsonl"
  _store_core switch widget >/dev/null || { exec 7>&-; rm -rf "$F"; return 1; }
  printf '%s\n' '{"id":"1700000000000000042","ts":"2026-12-02T10:00:00+11:00","to":"ana","from":"late","kind":"status","message":"a late writer"}' >&7
  exec 7>&-
  local out rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "DIFFERENT widget: a line the files gained after the switch sealed them is not in the store" || { echo "$out"; rm -rf "$F"; return 1; }
  _store_core reconcile widget >/dev/null || { rm -rf "$F"; return 1; }
  rc=0
  out="$(_store verify --from "$I" --workspace widget 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# A workspace the files hold keeps the strict comparison: a line only the store has is DIFFERENT, and the store is named.
test_store_verify_of_a_workspace_the_files_hold_names_a_line_only_the_store_has() {
  _store_fixture
  local S out rc=0; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { rm -rf "$F" "$S"; return 1; }
  python3 -c 'import sqlite3, sys
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("INSERT INTO mail (off, raw, rec, nl) SELECT (SELECT off + length(CAST(raw AS BLOB)) + nl FROM mail ORDER BY seq DESC LIMIT 1), ?, 1, 1 FROM mail LIMIT 1", (sys.argv[2],))' "$S/widget.db" '{"id":"1700000000000000011","ts":"2026-12-02T11:00:00+11:00","to":"ana","from":"steward","kind":"status","message":"store only"}' || { rm -rf "$F" "$S"; return 1; }
  out="$(_store verify --from "$F" --to "$S" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "DIFFERENT widget: the store has line 9" || { echo "$out"; rm -rf "$F" "$S"; return 1; }
  rm -rf "$F" "$S"
}

# A store that is damaged is refused by every reader, and comes back from its copy with the mail that was in its log alone.
test_store_a_damaged_store_is_restored_from_its_copy_and_a_whole_one_is_left() {
  _store_fixture
  local I out rc=0; I="$(_store_box)"
  cp "$F/widget.jsonl" "$F/alpha.jsonl" "$I/"
  _store_core switch widget >/dev/null || { rm -rf "$F"; return 1; }
  "$CEL_ROOT/bin/cel" inbox send ana "newest, in the log" --from steward --workspace widget >/dev/null || { rm -rf "$F"; return 1; }
  out="$(_store_core copy)" || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "widget: copied, 9 lines" || { rm -rf "$F"; return 1; }
  case "$out" in *alpha*) echo "a workspace on its files was named: $out"; rm -rf "$F"; return 1 ;; esac
  assert_contains "$(_store_core copy)" "widget: not changed since its copy of" || { rm -rf "$F"; return 1; }
  out="$(_store_core restore widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F"; return 1; }
  assert_contains "$out" "its store reads whole - nothing was changed" || { rm -rf "$F"; return 1; }
  rm -f "$I/widget.db-wal" "$I/widget.db-shm"; printf 'damaged on disk\n' > "$I/widget.db"
  rc=0; out="$(_store_core copy 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$F"; return 1; }
  assert_contains "$out" "is kept" || { rm -rf "$F"; return 1; }
  rc=0; "$CEL_ROOT/bin/cel" inbox read --for ana --workspace widget --all >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "a damaged store reads"; rm -rf "$F"; return 1; }
  out="$(_store_core restore widget 2>&1)" || { echo "$out"; rm -rf "$F"; return 1; }
  assert_contains "$out" "widget: restored from its copy of" || { rm -rf "$F"; return 1; }
  assert_contains "$("$CEL_ROOT/bin/cel" inbox read --for ana --workspace widget --all)" "newest, in the log" || { rm -rf "$F"; return 1; }
  assert_eq "$(cat "$I"/copies/widget.damaged-*.db)" "damaged on disk" || { rm -rf "$F"; return 1; }
  rm -rf "$F"
}

# An import that took only a cursor says so; "unchanged" is said only when nothing was taken.
test_store_import_that_took_only_a_cursor_says_so() {
  _store_fixture
  local S out; S="$(mktemp -d)"
  _store import --from "$F" --to "$S" >/dev/null || { rm -rf "$F" "$S"; return 1; }
  printf '1700000000000000009' >"$F/widget.ana.cursor"
  out="$(_store import --from "$F" --to "$S")" || { rm -rf "$F" "$S"; return 1; }
  assert_contains "$out" "widget: 6 records, 1 archive, 2 cursors - took 1 cursor change" || { rm -rf "$F" "$S"; return 1; }
  case "$(grep '^widget:' <<<"$out")" in *unchanged*) echo "a cursor change was said unchanged: $out"; rm -rf "$F" "$S"; return 1 ;; esac
  rm -rf "$F" "$S"
}

# A mixed box, asked by the readers: alpha stays on files, demo is switched to the store between its messages.
# count, read, open, export and a bounded watch each give one answer across both: every message once.
test_store_mixed_box_readers_give_one_answer_across_files_and_store() {
  local I out n ids watcher msg
  I="$(_store_box)"
  # --all-workspaces reads the registered workspaces: register both, each with its own folder
  mkdir -p "$I/../ws-alpha" "$I/../ws-demo"
  printf 'name: alpha\n' > "$I/../ws-alpha/workspace.yaml"
  printf 'name: demo\n' > "$I/../ws-demo/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s"}\n  demo: {path: "%s"}\n' "$I/../ws-alpha" "$I/../ws-demo" > "$I/../registry.yaml"
  export CEL_REGISTRY="$I/../registry.yaml"
  _store_send() { "$CEL_ROOT/bin/cel" inbox send root "$1" --from tester --workspace "$2" --kind blocked --fp "$3" >/dev/null 2>&1; }
  _store_send "a one" alpha fp-a1
  _store_send "d one" demo fp-d1
  _store_core switch demo >/dev/null || return 1
  _store_send "a two" alpha fp-a2
  _store_send "d two" demo fp-d2
  _store_send "a three" alpha fp-a3
  _store_send "d three" demo fp-d3
  assert_eq "$("$CEL_ROOT/bin/cel" inbox count --for root --all-workspaces)" 6 || return 1
  assert_eq "$("$CEL_ROOT/bin/cel" inbox count --for root --workspace alpha)" 3 || return 1
  assert_eq "$("$CEL_ROOT/bin/cel" inbox count --for root --workspace demo)" 3 || return 1
  out="$("$CEL_ROOT/bin/cel" inbox read --for root --all --all-workspaces)" || return 1
  for msg in "a one" "d one" "a two" "d two" "a three" "d three"; do
    assert_eq "$(grep -c "$msg" <<<"$out")" 1 || { echo "$out"; return 1; }
  done
  out="$("$CEL_ROOT/bin/cel" inbox open --for root --all-workspaces)" || return 1
  assert_eq "$(wc -l <<<"$out" | tr -d ' ')" 6 || { echo "open: $out"; return 1; }
  assert_eq "$(grep -c '^\[alpha\]' <<<"$out")" 3 || { echo "open: $out"; return 1; }
  assert_eq "$(grep -c '^\[demo\]' <<<"$out")" 3 || { echo "open: $out"; return 1; }
  out="$("$CEL_ROOT/bin/cel" inbox export --all-workspaces --seq)" || return 1
  ids="$(grep -o '"id":"[0-9]*"' <<<"$out" | sort)"
  assert_eq "$(wc -l <<<"$ids" | tr -d ' ')" 6 || return 1
  assert_eq "$(uniq <<<"$ids" | wc -l | tr -d ' ')" 6 || { echo "ids repeat across the two: $ids"; return 1; }
  # a watch of both: a message to each, sent while it runs, is printed once each
  /usr/bin/timeout 4 "$CEL_ROOT/bin/cel" inbox watch --for root --all-workspaces >"$I/watch.out" 2>/dev/null &
  watcher=$!
  sleep 1.5
  _store_send "a four" alpha fp-a4
  _store_send "d four" demo fp-d4
  sleep 2
  kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null || true
  n="$(grep -c 'a four' "$I/watch.out")"; assert_eq "$n" 1 || { cat "$I/watch.out"; return 1; }
  n="$(grep -c 'd four' "$I/watch.out")"; assert_eq "$n" 1 || { cat "$I/watch.out"; return 1; }
  rm -rf "$I"
}

# A WRITER THAT IS FROZEN with the store's write lock takes reading from nobody: a count and an export answer in a few
# seconds with the mail as it is shown, and say on stderr that they were early. A wait never settles on such a count.
test_store_a_frozen_writer_holds_up_no_single_read_and_settles_no_wait() {
  local I frozen waiter t out i; I="$(_store_box)"
  printf '%s\n' '{"id":"1700000000000000001","ts":"2026-12-01T10:00:00+11:00","to":"ana","from":"steward","kind":"status","message":"shown"}' >"$I/widget.jsonl"
  _store_core switch widget >/dev/null || return 1
  python3 - "$I/widget.db" "$I/../go" <<'PY' &
import os, sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("BEGIN IMMEDIATE")
open(sys.argv[2] + ".frozen", "w").close()
while not os.path.exists(sys.argv[2]):
    time.sleep(0.05)
c.execute("ROLLBACK")
PY
  frozen=$!
  for i in {1..100}; do [ -e "$I/../go.frozen" ] && break; sleep 0.1; done
  CEL_INBOX_WAIT_POLL=60 "$CEL_ROOT/bin/cel" inbox wait --for bob --workspace widget >"$I/../wait.out" 2>&1 & waiter=$!
  t=$SECONDS
  assert_eq "$("$CEL_ROOT/bin/cel" inbox count --for ana --workspace widget 2>"$I/../count.err")" 1 || return 1
  out="$("$CEL_ROOT/bin/cel" inbox export --workspace widget 2>"$I/../export.err")" || { cat "$I/../export.err"; return 1; }
  [ $((SECONDS - t)) -le 12 ] || { echo "two reads took $((SECONDS - t)) s"; return 1; }
  assert_contains "$out" '"message":"shown"' || return 1
  for i in count export; do assert_contains "$(cat "$I/../$i.err")" "a newer message may be on its way" || return 1; done
  kill -0 "$waiter" 2>/dev/null || { echo "the wait ended: $(cat "$I/../wait.out")"; return 1; }
  : >"$I/../go"; wait "$frozen" || return 1
  assert_eq "$("$CEL_ROOT/bin/cel" inbox count --for ana --workspace widget 2>&1)" 1 || return 1
  "$CEL_ROOT/bin/cel" inbox send bob "after the thaw" --from steward --workspace widget >/dev/null 2>&1 || return 1
  for i in {1..100}; do kill -0 "$waiter" 2>/dev/null || break; sleep 0.1; done
  assert_contains "$(cat "$I/../wait.out")" "after the thaw" || { kill "$waiter" 2>/dev/null; return 1; }
}

# A mixed box: one workspace on files and one in the store give one list, ids unique and in order across both.
test_store_mixed_box_lists_both_kinds_with_one_answer() {
  _store_fixture
  local I out; I="$(_store_box)"
  printf '%s\n' '{"id":"1700000000000000001","ts":"2026-12-01T10:00:00+11:00","to":"ana","from":"steward","kind":"status","message":"files one"}' >"$I/alpha.jsonl"
  cp "$F/widget.jsonl" "$I/widget.jsonl"
  _store_core switch widget >/dev/null || { rm -rf "$F"; return 1; }
  out="$("$CEL_ROOT/bin/cel" inbox workspaces)" || { rm -rf "$F"; return 1; }
  assert_eq "$out" "$(printf 'alpha\nwidget')" || { rm -rf "$F"; return 1; }
  out="$("$CEL_ROOT/bin/cel" inbox export --all-workspaces --seq)" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "[alpha]" || { rm -rf "$F"; return 1; }
  assert_contains "$out" "[widget]" || { rm -rf "$F"; return 1; }
  # alpha's one record is listed once, before widget's: ids are unique across the two workspaces
  assert_eq "$(grep -c '"id":"1700000000000000001"' <<<"$out")" 1 || { echo "alpha's id not once: $out"; rm -rf "$F"; return 1; }
  assert_eq "$(grep -o '^\[[a-z]*\]' <<<"$out" | uniq | tr '\n' ' ')" "[alpha] [widget] " || { echo "order: $out"; rm -rf "$F"; return 1; }
  rm -rf "$F"
}
