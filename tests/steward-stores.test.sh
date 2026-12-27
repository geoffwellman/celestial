# shellcheck shell=bash
# `cel steward --step stores` against a fixture box whose workspace alpha keeps
# its mail in the store and beta in its files: late lines are taken into the
# store, the store is copied once an hour, and root is told of what is wrong,
# once, in a mailbox that takes mail (rust/crates/cel-steward/src/steps/stores.rs).
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

_stores_box() {
  sp_setup || return 1
  local ws
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  for ws in alpha beta; do
    mkdir -p "$SP_FX/$ws"
    printf 'name: %s\n' "$ws" > "$SP_FX/$ws/workspace.yaml"
    printf '  %s: {path: "%s/%s"}\n' "$ws" "$SP_FX" "$ws" >> "$CEL_REGISTRY"
    printf '{"id":"1700000000000000001","ts":"2026-12-01T10:00:00Z","to":"ana","from":"bo","kind":"status","message":"%s"}\n' "$ws" > "$CEL_INBOX_DIR/$ws.jsonl"
  done
  exec 7>>"$CEL_INBOX_DIR/alpha.jsonl"
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store switch alpha >/dev/null || return 1
}
_stores() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step stores 2>/dev/null; }
_alpha() { "$CEL_ROOT/bin/cel" inbox export --workspace alpha 2>/dev/null; }
_open() { "$CEL_ROOT/bin/cel" inbox open --for root --workspace "$1" 2>/dev/null; }
_end() { exec 7>&-; sp_teardown; return "$1"; }

test_stores_takes_a_late_line_and_looks_again_only_when_a_sealed_file_changed() {
  _stores_box || { _end 1; return 1; }
  _stores >/dev/null || { _end 1; return 1; }
  local before; before="$(stat -c '%Y %s' "$CEL_INBOX_DIR/alpha.db-wal" 2>/dev/null)"
  printf '%s\n' '{"id":"1700000000000000042","ts":"2026-12-02T10:00:00Z","to":"ana","from":"late","kind":"status","message":"a late writer"}' >&7
  assert_contains "$(_stores)" "took 1 late line" || { _end 1; return 1; }
  assert_contains "$(_alpha)" "a late writer" || { _end 1; return 1; }
  # nothing changed: nothing is said, and no command runs
  rm -f "$CEL_INBOX_DIR/copies/alpha.db"
  assert_eq "$(_stores)" "" || { _end 1; return 1; }
  [ ! -e "$CEL_INBOX_DIR/copies/alpha.db" ] || { echo "copied again within the hour"; _end 1; return 1; }
  assert_eq "$(_alpha | grep -c 'a late writer')" 1 || { _end 1; return 1; }
  _end 0
}

# A store in charge keeps its files closed. A switch of an older build leaves them read-only, and a kill can leave one at
# 0400: the next look closes it and says so once, and a look that finds them closed says nothing and runs nothing.
test_stores_closes_a_workspace_whose_files_are_open_and_says_so_once() {
  _stores_box || { _end 1; return 1; }
  _stores >/dev/null || { _end 1; return 1; }
  assert_eq "$(stat -c %a "$CEL_INBOX_DIR/alpha.jsonl")" 0 || { _end 1; return 1; }
  chmod 0444 "$CEL_INBOX_DIR/alpha.jsonl"
  assert_contains "$(_stores)" "closed" || { _end 1; return 1; }
  assert_eq "$(stat -c %a "$CEL_INBOX_DIR/alpha.jsonl")" 0 || { _end 1; return 1; }
  assert_eq "$(_stores)" "" || { _end 1; return 1; }
  _end 0
}

test_stores_copies_a_store_every_hour_and_a_workspace_on_its_files_never() {
  _stores_box || { _end 1; return 1; }
  local c="$CEL_INBOX_DIR/copies"
  "$CEL_ROOT/bin/cel" inbox send ana "sent since the switch" --from bo --workspace alpha >/dev/null || { _end 1; return 1; }
  _stores >/dev/null
  assert_eq "$(ls "$c" | grep -v '^20')" alpha.db || { _end 1; return 1; }
  grep -aq "sent since the switch" "$c/alpha.db" || { echo "the copy lacks the newest mail"; _end 1; return 1; }
  "$CEL_ROOT/bin/cel" inbox send ana "an hour later" --from bo --workspace alpha >/dev/null || { _end 1; return 1; }
  _stores >/dev/null
  if grep -aq "an hour later" "$c/alpha.db"; then echo "copied before the hour was up"; _end 1; return 1; fi
  CEL_STEWARD_STORE_COPY_SECS=0 _stores >/dev/null
  grep -aq "an hour later" "$c/alpha.db" || { echo "not copied after the hour"; _end 1; return 1; }
  # the day's first copy stays, and its mail is read the way docs/inbox.md says
  local day; day="$(cd "$c" && printf '%s\n' 20*)"
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store export --from "$c/$day" --to "$SP_FX/old" --workspace alpha >/dev/null || { _end 1; return 1; }
  assert_eq "$(jq -r .message "$SP_FX/old/alpha.jsonl" | tail -1)" "sent since the switch" || { _end 1; return 1; }
  _end 0
}

# A quiet mailbox and a copy that fails both leave an old copy: doctor tells them apart by when the copy was last checked.
test_doctor_says_when_a_stores_copy_was_checked_and_when_it_changed() {
  _stores_box || { _end 1; return 1; }
  source "$CEL_ROOT/lib/doctor.sh"
  local c="$CEL_INBOX_DIR/copies/alpha.db" line changed rc=0
  _stores >/dev/null
  line="$(doctor_store_copy_line alpha)" || { echo "a fresh copy is bad: $line"; _end 1; return 1; }
  assert_contains "$line" "alpha: the copy of its mail store was checked at " || { _end 1; return 1; }
  changed="${line##*last changed at }"
  touch -d '5 hours ago' "$c"
  line="$(doctor_store_copy_line alpha)" || rc=$?
  assert_eq "$rc" 1 || { echo "$line"; _end 1; return 1; }
  assert_contains "$line" "that check is 5 h old" || { _end 1; return 1; }
  # no mail came: the next hourly look makes it right, and the copy is the one it was
  CEL_STEWARD_STORE_COPY_SECS=0 _stores >/dev/null
  line="$(doctor_store_copy_line alpha)" || { echo "still bad after a check: $line"; _end 1; return 1; }
  assert_eq "${line##*last changed at }" "$changed" || { _end 1; return 1; }
  # a workspace on its files has no line; one whose store is gone has a red one
  assert_eq "$(doctor_store_copy_line beta; echo $?)" 0 || { _end 1; return 1; }
  # - also where its sealed mailbox was not closed yet, or a kill left it open to read
  rm -f "$CEL_INBOX_DIR"/alpha.db*
  local mode; for mode in 000 400 444; do
    chmod "$mode" "$CEL_INBOX_DIR/alpha.jsonl"
    if line="$(doctor_store_copy_line alpha)"; then echo "a lost store beside a $mode mailbox is good: $line"; _end 1; return 1; fi
    assert_contains "$line" "alpha: its mail store cannot be read" || { _end 1; return 1; }
  done
  _end 0
}

# Its own mailbox takes no mail then, so root reads it in another; once; and the word is taken back after the restore.
test_stores_tells_root_once_of_a_damaged_store_where_mail_is_taken_and_takes_it_back() {
  _stores_box || { _end 1; return 1; }
  rm -f "$CEL_INBOX_DIR/alpha.db-wal" "$CEL_INBOX_DIR/alpha.db-shm"
  printf 'damaged on disk\n' > "$CEL_INBOX_DIR/alpha.db"
  local i; for i in 1 2 3; do _stores >/dev/null; done
  local open; open="$(_open beta)"
  assert_contains "$open" "the hourly copy of alpha's mail store failed" || { _end 1; return 1; }
  assert_contains "$open" "cel store restore alpha" || { _end 1; return 1; }
  # doctor is red at once, though the last good check is of a moment ago
  source "$CEL_ROOT/lib/doctor.sh"
  if doctor_store_copy_line alpha >/dev/null; then echo "doctor is green over a damaged store"; _end 1; return 1; fi
  assert_eq "$(grep -c 'hourly copy of alpha' "$CEL_INBOX_DIR/beta.jsonl")" 1 || { cat "$CEL_INBOX_DIR/beta.jsonl"; _end 1; return 1; }
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store restore alpha >/dev/null || { _end 1; return 1; }
  _stores >/dev/null
  case "$(_open beta)" in *"mail store"*) echo "still open: $(_open beta)"; _end 1; return 1 ;; esac
  _end 0
}

# Back on its files, the workspace is not looked at any more: what root was told goes too.
test_stores_takes_its_word_back_when_the_workspace_is_back_on_its_files() {
  _stores_box || { _end 1; return 1; }
  rm -f "$CEL_INBOX_DIR/alpha.db-wal" "$CEL_INBOX_DIR/alpha.db-shm"
  printf 'damaged on disk\n' > "$CEL_INBOX_DIR/alpha.db"
  _stores >/dev/null
  assert_contains "$(_open beta)" "alpha's mail store" || { _end 1; return 1; }
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store restore alpha >/dev/null || { _end 1; return 1; }
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store back alpha >/dev/null || { _end 1; return 1; }
  _stores >/dev/null
  case "$(_open beta)" in *"mail store"*) echo "still open: $(_open beta)"; _end 1; return 1 ;; esac
  _end 0
}
