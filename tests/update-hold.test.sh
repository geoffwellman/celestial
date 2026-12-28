# shellcheck shell=bash
# THE UPDATE HOLD (lib/update-hold.sh): a quiet period `cel update` keeps itself. Every test works on a fixture plane - a git
# repo with two release tags and a main ahead of them, in a workspace of its own - a fixture home, and a fixture mail that
# records what the hold sends; no test touches the live box. Who is asking is set the way cel tells it: an agent by its
# launch marks (CEL_ROLE, CEL_INBOX_ME), core by CEL_ROLE=core, a person by the terminal seam (CEL_DECIDE_TTY=1), a script
# or a timer by no mark and no terminal (CEL_DECIDE_TTY=0).
source "$CEL_ROOT/lib/common.sh"

_UH_REPO="$CEL_ROOT" # the real plane, captured before CEL_ROOT is moved
source "$_UH_REPO/lib/update.sh"
source "$_UH_REPO/tests/lib/dash-boot.sh"

_uh_fixture() { # -> T, ROOT (the plane, in a workspace), ORIGIN, LOG; CEL_ROOT points at the fake plane
  T="$(mktemp -d)"
  mkdir -p "$T/ws" "$T/home/.local/share"
  ORIGIN="$T/alpha.git"
  ROOT="$T/ws/alpha"
  LOG="$T/log"
  : >"$LOG"
  printf 'name: widget\nrepos:\n  - name: alpha\n' >"$T/ws/workspace.yaml"
  git init -q --bare "$ORIGIN"
  git init -q -b main "$ROOT"
  git -C "$ROOT" config user.email t@example.com
  git -C "$ROOT" config user.name tester
  printf '# Changelog\n\n## [0.1.0] - 2026-01-01\n\n### Added\n- alpha groundwork\n' >"$ROOT/CHANGELOG.md"
  printf '0.1.0\n' >"$ROOT/VERSION"
  # the first release carries the hold library only when a test asks for a previous build that knows holds (_UH_PREV_HAS_HOLD=1)
  [ -z "${_UH_PREV_HAS_HOLD:-}" ] || { mkdir -p "$ROOT/lib" && cp "$_UH_REPO/lib/update-hold.sh" "$ROOT/lib/update-hold.sh"; }
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm 'release 0.1.0'
  git -C "$ROOT" tag v0.1.0
  printf '0.2.0\n' >"$ROOT/VERSION"
  git -C "$ROOT" commit -qam 'release 0.2.0'
  git -C "$ROOT" tag v0.2.0
  git -C "$ROOT" remote add origin "$ORIGIN"
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard v0.1.0 # the installed box sits at v0.1.0
  export CEL_ROOT="$ROOT"
  export HOME="$T/home" XDG_DATA_HOME="$T/home/.local/share"
  export CEL_UPDATE_DIR="$T/home/.local/share/cel/update"
  export CEL_CONFIG_FILE="$T/config.yaml" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
  export CEL_UPDATE_HOLD_NOW="$(date +%s)"
  unset CEL_ROLE CEL_ROLE_FILE CEL_INBOX_ME CEL_PRODUCT CEL_TEAM CEL_TEAM_ROLE CEL_TEAM_MEMBER
  export CEL_DECIDE_TTY=0
  MAIL="$T/mail"
  : >"$MAIL"
  # the one runtime call the hold makes: its identity (whoami) and its mail (send), recorded one line each
  cmd_inbox() {
    if [ "$1" = whoami ]; then printf '%s\n' "${CEL_INBOX_ME:-}"; return 0; fi
    printf '%s\n' "$*" >>"$MAIL"
  }
  # Agent updaters, gateway registration and the sessions' reapply have their own suites; these tests never run them.
  _update_reapply() { printf 'reapply\n' >>"$LOG"; }
  _update_components() { return 0; }
  _update_safety_settings() { return 0; }
  _update_stale_gateway_env() { :; }
  _update_verify() {
    printf 'verify\n' >>"$LOG"
    _UPDATE_AFTER="$LOG.doctor"
    printf 'doctor: OK\n' >"$_UPDATE_AFTER"
    return 0
  }
  # the product's live lanes: one, named as cel names a lane
  _uh_lanes() { printf 'alpha-a1b2-implement\n'; }
  # an empty herdr roster behind any stub a test puts first (the update lists the long-lived agents)
  mkdir -p "$T/roster-bin"
  printf '#!/bin/sh\n[ "$1 $2" = "agent list" ] || exit 1\necho %s\n' "'{\"result\":{\"agents\":[]}}'" >"$T/roster-bin/herdr"
  chmod +x "$T/roster-bin/herdr"; PATH="$T/roster-bin:$PATH"
}
_uh_cleanup() {
  CEL_ROOT="$_UH_REPO"
  unset CEL_CONFIG_FILE CEL_REGISTRY CEL_INBOX_DIR CEL_UPDATE_HOLD_NOW CEL_UPDATE_DIR CEL_DECIDE_TTY
  rm -rf "$T"
}

# Who is asking, set as cel reads it (see the header).
_as_owner() { unset CEL_ROLE CEL_ROLE_FILE CEL_INBOX_ME; export CEL_DECIDE_TTY=1; }
_as_core() { unset CEL_ROLE_FILE CEL_INBOX_ME; export CEL_ROLE=core CEL_DECIDE_TTY=0; }
_as_agent() { unset CEL_ROLE_FILE; export CEL_ROLE=solo CEL_INBOX_ME="$1" CEL_DECIDE_TTY=0; }
_as_script() { unset CEL_ROLE CEL_ROLE_FILE CEL_INBOX_ME; export CEL_DECIDE_TTY=0; }

# Everything the fixture holds - its home, its plane, its mail and its log - by path, size, mode, time and content: a refused
# update must leave every one of them as it was.
_uh_snap() {
  ( cd "$T" && find . -mindepth 1 -printf '%p %s %m %T@\n' | sort
    find . -type f -print0 | sort -z | xargs -0 sha256sum ) 2>/dev/null
}
_uh_last() { printf '%s\n' "$1" | tail -n1; }
# A hold placed by the owner, as the owner's shell would place it.
_uh_place() { # <why> <until>
  ( _as_owner; cmd_update hold --why "$1" --until "$2" ) >"$T/placed.out" 2>&1
}
_uh_id() { jq -r .id "$CEL_UPDATE_DIR/hold.json"; }

# THE GATE: a changing update refused, the last line says who placed, why, until when and who can lift it, and nothing
# in the fixture changed. Four callers: an agent, core, a script and a timer.
_uh_refused_by() { # <who: agent|core|script|timer>
  local before out rc=0 last
  _uh_fixture
  _as_owner; _uh_place "keeping the quiet day for the evidence" +2h
  case "$1" in
    agent) _as_agent alpha-orch ;;
    core) _as_core ;;
    script) _as_script ;;
    timer) _as_script; exec 0</dev/null ;;
  esac
  before="$(_uh_snap)"
  out="$(cmd_update 2>&1)" || rc=$?
  last="$(_uh_last "$out")"
  assert_eq "$rc" 1 || { _uh_cleanup; return 1; }
  assert_contains "$last" "refused, nothing changed" || { _uh_cleanup; return 1; }
  assert_contains "$last" "placed by the owner" || { _uh_cleanup; return 1; }
  assert_contains "$last" "keeping the quiet day for the evidence" || { _uh_cleanup; return 1; }
  assert_contains "$last" "until " || { _uh_cleanup; return 1; }
  assert_contains "$last" "the owner or core can lift it (cel update lift)" || { _uh_cleanup; return 1; }
  assert_eq "$(_uh_snap)" "$before" || { echo "the refused update changed the fixture"; diff <(printf '%s\n' "$before") <(_uh_snap) | head; _uh_cleanup; return 1; }
  [ ! -s "$LOG" ] || { echo "the refused update ran: $(cat "$LOG")"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a1: an agent, core, a script and a timer are each refused, and nothing changes (their logs included).
test_a1_an_agent_is_refused_and_nothing_changes() { _uh_refused_by agent; }
test_a1_core_is_refused_and_nothing_changes() { _uh_refused_by core; }
test_a1_a_script_is_refused_and_nothing_changes() { _uh_refused_by script; }
test_a1_a_timer_is_refused_and_nothing_changes() { _uh_refused_by timer; }

# a1: every form that changes something is refused, a script's or the owner's alike, before anything is fetched or logged,
# and --check and --rollback are not refused.
test_a1_every_changing_form_is_refused_and_check_is_not() {
  _uh_fixture
  _as_owner; _uh_place "quiet day" +2h
  local form out rc before
  _as_script
  before="$(_uh_snap)"
  for form in "" "--channel main" "--skip-agents" "--restart-orchestrators" "--reconcile" "--components" "--channel release"; do
    rc=0
    # shellcheck disable=SC2086
    out="$(cmd_update $form 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "cel update $form went on"; _uh_cleanup; return 1; }
    assert_contains "$(_uh_last "$out")" "refused, nothing changed" || { echo "cel update $form: $out"; _uh_cleanup; return 1; }
  done
  assert_eq "$(_uh_snap)" "$before" || { _uh_cleanup; return 1; }
  rc=0; out="$(cmd_update --check 2>&1)" || rc=$?
  assert_contains "$out" "update hold" || { echo "--check does not name the hold: $out"; _uh_cleanup; return 1; }
  rc=0; out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_contains "$out" "stands" || { echo "--rollback does not say the hold stands: $out"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a1: the refusal's line also says what the owner can do, and what the hold is for, in words a person reads: the refusal for
# the owner names the --despite id before its last line.
test_a1_the_owner_is_told_the_id_for_despite_before_the_refusal() {
  _uh_fixture
  _as_owner; _uh_place "quiet day" +2h
  local id out
  id="$(_uh_id)"
  _as_owner
  out="$(cmd_update 2>&1)" && { echo "the owner's plain update went on"; _uh_cleanup; return 1; }
  assert_contains "$out" "cel update --despite $id" || { _uh_cleanup; return 1; }
  case "$(_uh_last "$out")" in *"--despite"*) echo "the despite hint is the last line"; _uh_cleanup; return 1 ;; esac
  _uh_cleanup
}

# a1: placing needs an agent or a person that may: core, the owner, or the plane product's lead. Anyone else is told who may.
test_a1_only_core_the_owner_and_the_lead_place_a_hold() {
  _uh_fixture
  local out rc before
  before="$(_uh_snap)"
  _as_agent alpha-orch
  rc=0; out="$(cmd_update hold --why "a try" --until +2h 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _uh_cleanup; return 1; }
  assert_contains "$out" "alpha-lead" || { echo "not told who may place: $out"; _uh_cleanup; return 1; }
  assert_eq "$(_uh_snap)" "$before" || { _uh_cleanup; return 1; }
  _as_script
  rc=0; out="$(cmd_update hold --why "a try" --until +2h 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _uh_cleanup; return 1; }
  # the lead does place one
  _as_agent alpha-lead
  rc=0; out="$(cmd_update hold --why "the lead's quiet day" --until +2h 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "the lead could not place: $out"; _uh_cleanup; return 1; }
  assert_contains "$(jq -r .placed_by "$CEL_UPDATE_DIR/hold.json")" alpha-lead || { _uh_cleanup; return 1; }
  # core places too, once the lead's is lifted
  _as_core; cmd_update lift >/dev/null 2>&1
  rc=0; out="$(cmd_update hold --why "core's" --until +1h 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "core could not place: $out"; _uh_cleanup; return 1; }
  assert_eq "$(jq -r .placed_by "$CEL_UPDATE_DIR/hold.json")" core || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# a1: one hold at a time. A second placed by another is refused and shows the one that stands; the same person may change
# its reason or its end.
test_a1_one_hold_at_a_time_and_only_its_placer_changes_it() {
  _uh_fixture
  _as_owner; _uh_place "first" +2h
  local id out rc
  id="$(_uh_id)"
  _as_core
  rc=0; out="$(cmd_update hold --why "second" --until +3h 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _uh_cleanup; return 1; }
  assert_contains "$out" "$id" || { echo "the standing hold is not shown: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" '"first"' || { _uh_cleanup; return 1; }
  _as_owner
  rc=0; out="$(cmd_update hold --why "first, extended" --until +5h 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "the placer could not change it: $out"; _uh_cleanup; return 1; }
  assert_eq "$(jq -r .why "$CEL_UPDATE_DIR/hold.json")" "first, extended" || { _uh_cleanup; return 1; }
  assert_eq "$(jq -r .id "$CEL_UPDATE_DIR/hold.json")" "$id" || { _uh_cleanup; return 1; }
  rc=0; out="$(cmd_update hold --why "x" --until +8d 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "a change past seven days went through"; _uh_cleanup; return 1; }
  assert_contains "$(cat "$CEL_UPDATE_DIR/hold-history.jsonl")" '"event":"changed"' || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# a1: a hold file that is there and cannot be read refuses the update, and says so - it is never taken for no hold.
test_a1_a_hold_file_that_cannot_be_read_refuses_the_update() {
  _uh_fixture
  mkdir -p "$CEL_UPDATE_DIR"
  printf '{"id": "0123abcd", "placed_by":\n' >"$CEL_UPDATE_DIR/hold.json"
  local out rc=0 before
  before="$(_uh_snap)"
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _uh_cleanup; return 1; }
  assert_contains "$(_uh_last "$out")" "cannot be read" || { echo "$out"; _uh_cleanup; return 1; }
  case "$out" in *"no hold"*) echo "read as no hold: $out"; _uh_cleanup; return 1 ;; esac
  assert_eq "$(_uh_snap)" "$before" || { _uh_cleanup; return 1; }
  # --rollback goes on in spite of a file it cannot read, and says so
  out="$(cmd_update --rollback 2>&1)" || true
  assert_contains "$out" "cannot be read" || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# a2: the owner alone updates in spite of a hold, by the option that names it. An update that goes on is recorded with the
# time and the versions; a wrong id, or anyone but the owner, is refused and nothing moves.
test_a2_the_owner_alone_updates_in_spite_of_a_hold_by_its_id() {
  _uh_fixture
  _as_owner; _uh_place "quiet day" +2h
  local id out rc
  id="$(_uh_id)"
  _as_agent alpha-orch
  rc=0; out="$(cmd_update --despite "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "an agent updated in spite of the hold"; _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.1.0^{commit})" || { _uh_cleanup; return 1; }
  _as_core
  rc=0; out="$(cmd_update --despite "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "core updated in spite of the hold"; _uh_cleanup; return 1; }
  _as_owner
  rc=0; out="$(cmd_update --despite 00000000 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "a wrong id went through"; _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.1.0^{commit})" || { _uh_cleanup; return 1; }
  rc=0; out="$(cmd_update --despite "$id" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "the owner could not update in spite of it: $out"; _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.2.0^{commit})" || { echo "the owner's update did not land"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a2: the update in spite of a hold is recorded in the history, with the time and the versions it moved from and to.
test_a2_an_update_in_spite_of_a_hold_is_recorded_with_its_versions() {
  _uh_fixture
  _as_owner; _uh_place "quiet day" +2h
  local id line rc=0
  id="$(_uh_id)"
  cmd_update --despite "$id" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { _uh_cleanup; return 1; }
  line="$(grep '"event":"despite"' "$CEL_UPDATE_DIR/hold-history.jsonl")" || { echo "no despite line"; _uh_cleanup; return 1; }
  assert_eq "$(jq -r .id <<<"$line")" "$id" || { _uh_cleanup; return 1; }
  assert_eq "$(jq -r .by <<<"$line")" owner || { _uh_cleanup; return 1; }
  assert_contains "$(jq -r .at <<<"$line")" "T" || { _uh_cleanup; return 1; }
  assert_contains "$(jq -r .from <<<"$line")" "v0.1.0" || { echo "from: $line"; _uh_cleanup; return 1; }
  assert_contains "$(jq -r .to <<<"$line")" "v0.2.0" || { echo "to: $line"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a2: the two children an admitted update starts (--reconcile, --components) run under the hold it was admitted under; a
# person who runs either by hand, with no update admitted, is refused like any other changing form.
test_a2_the_children_of_an_admitted_update_run_under_the_hold() {
  _uh_fixture
  _as_owner; _uh_place "quiet day" +2h
  local id rc=0 out
  id="$(_uh_id)"
  out="$(cmd_update --despite "$id" 2>&1)" || { echo "the owner's update was refused: $out"; _uh_cleanup; return 1; }
  rc=0; ( CEL_UPDATE_ADMITTED=1 cmd_update --reconcile ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { echo "an admitted update's reconcile child was refused"; _uh_cleanup; return 1; }
  _as_script
  rc=0; out="$(cmd_update --reconcile 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "--reconcile by hand went through under a hold: $out"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a3: "until" is read the way cel reads a time: +<n>h and +<n>d count from now; HH:MM is the next such time - today while it
# is still ahead, else tomorrow; an ISO timestamp is read as it is written.
test_a3_until_reads_offsets_clock_times_and_timestamps() {
  _uh_fixture
  local now e hm rc=0
  now="$(_uh_now)"
  e="$(_uh_parse_until +3h)"; assert_eq "$e" $((now + 10800)) || { _uh_cleanup; return 1; }
  e="$(_uh_parse_until +2d)"; assert_eq "$e" $((now + 172800)) || { _uh_cleanup; return 1; }
  e="$(_uh_parse_until 2030-01-01T00:00:00Z)"; assert_eq "$e" 1893456000 || { _uh_cleanup; return 1; }
  hm="$(date -d '+1 hour' +%H:%M)"
  e="$(_uh_parse_until "$hm")"
  [ "$e" -gt "$now" ] && [ "$e" -le $((now + 3600 + 60)) ] || { echo "$hm read as $e (now $now)"; _uh_cleanup; return 1; }
  hm="$(date -d '-1 hour' +%H:%M)"
  e="$(_uh_parse_until "$hm")"
  [ "$e" -gt $((now + 82800 - 60)) ] && [ "$e" -le $((now + 86400 + 60)) ] || { echo "a passed $hm read as $e (now $now): not tomorrow"; _uh_cleanup; return 1; }
  _uh_parse_until "not a time" >/dev/null 2>&1 && rc=1
  assert_eq "$rc" 0 || { echo "an unreadable time was read"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a2: lifting is for whoever placed the hold, core and the owner. Anyone else is refused and told who may.
test_a2_the_placer_core_and_the_owner_lift_and_others_do_not() {
  _uh_fixture
  _as_agent alpha-lead; cmd_update hold --why "lead's" --until +2h >/dev/null 2>&1
  local rc out before
  before="$(_uh_snap)"
  _as_agent alpha-orch
  rc=0; out="$(cmd_update lift 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "another agent lifted it: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" "alpha-lead, core or the owner" || { _uh_cleanup; return 1; }
  assert_eq "$(_uh_snap)" "$before" || { _uh_cleanup; return 1; }
  _as_script
  rc=0; out="$(cmd_update lift 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "a script lifted it"; _uh_cleanup; return 1; }
  _as_agent alpha-lead
  rc=0; cmd_update lift >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { echo "the placer could not lift it"; _uh_cleanup; return 1; }
  [ ! -e "$CEL_UPDATE_DIR/hold.json" ] || { echo "the lift left the hold"; _uh_cleanup; return 1; }
  cmd_update hold --why "owner's" --until +2h >/dev/null 2>&1 || true
  # the owner lifts a hold an agent placed
  rc=0; ( _as_owner; cmd_update lift >/dev/null 2>&1 ) || rc=$?
  assert_eq "$rc" 0 || { echo "the owner could not lift it"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a3: a hold ends by itself at its end: the update goes on once its time has passed, with no steward to see it.
test_a3_a_hold_ends_by_itself_and_the_update_goes_on() {
  _uh_fixture
  _as_owner; _uh_place "two hours" +2h
  local rc=0 out
  _as_script
  CEL_UPDATE_HOLD_NOW=$(( $(date +%s) + 3 * 3600 )) cmd_update >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { echo "the update was still refused after its end"; _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.2.0^{commit})" || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# a3: the steward takes an ended hold down, its history says ended, and each agent that may update is told - once: the next
# tick finds nothing and says nothing.
test_a3_the_steward_takes_an_ended_hold_down_and_tells_once() {
  _uh_fixture
  _as_owner; _uh_place "two hours" +2h
  local id
  id="$(_uh_id)"
  : >"$MAIL"
  CEL_UPDATE_HOLD_NOW=$(( $(date +%s) + 3 * 3600 )) _update_hold_sweep >/dev/null 2>&1
  [ ! -e "$CEL_UPDATE_DIR/hold.json" ] || { echo "the ended hold is still there"; _uh_cleanup; return 1; }
  assert_contains "$(tail -n1 "$CEL_UPDATE_DIR/hold-history.jsonl")" '"event":"ended"' || { _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$id-ended" "$MAIL")" 4 || { echo "the end was not told to each of root, the orchestrator, the lead and the lane:"; cat "$MAIL"; _uh_cleanup; return 1; }
  : >"$MAIL"
  CEL_UPDATE_HOLD_NOW=$(( $(date +%s) + 4 * 3600 )) _update_hold_sweep >/dev/null 2>&1
  [ ! -s "$MAIL" ] || { echo "the next pass told again"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a3: a hold is always to an end, and no more than seven days off when it is placed or changed.
test_a3_a_hold_has_an_end_and_is_at_most_seven_days() {
  _uh_fixture
  local rc
  _as_owner
  out="$( (cmd_update hold --why "no end") 2>&1)" && { echo "a hold with no end was placed"; _uh_cleanup; return 1; }
  assert_contains "$out" "a hold needs an end" || { _uh_cleanup; return 1; }
  out="$( (cmd_update hold --why "long" --until +8d) 2>&1)" && { echo "a hold of eight days was placed"; _uh_cleanup; return 1; }
  assert_contains "$out" "more than seven days off" || { _uh_cleanup; return 1; }
  rc=0; ( cmd_update hold --why "a week" --until +7d ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { echo "a hold of seven days was refused"; _uh_cleanup; return 1; }
  [ -e "$CEL_UPDATE_DIR/hold.json" ] || { echo "the seven-day hold was not written"; _uh_cleanup; return 1; }
  ( cmd_update lift ) >/dev/null 2>&1
  out="$( (cmd_update hold --why "past" --until "$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)") 2>&1)" && { echo "a hold ending in the past was placed"; _uh_cleanup; return 1; }
  assert_contains "$out" "is in the past" || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# a3: placing over a hold that has run out takes that one down first, as the steward does: its history says ended, each
# recipient is told it ended, and the new hold is the one that stands.
test_a3_a_new_hold_takes_down_an_expired_one_first() {
  _uh_fixture
  _as_owner; _uh_place "first" +2h
  local old now
  old="$(_uh_id)"; now="$(_uh_now)"
  : >"$MAIL"
  ( CEL_UPDATE_HOLD_NOW=$((now + 3 * 3600)) cmd_update hold --why "second" --until +2h ) >/dev/null 2>&1 || { echo "the new hold was refused"; _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$old-ended" "$MAIL")" 4 || { echo "the old hold's end was not told once to each:"; cat "$MAIL"; _uh_cleanup; return 1; }
  assert_contains "$(grep '"event":"ended"' "$CEL_UPDATE_DIR/hold-history.jsonl")" "\"id\":\"$old\"" || { _uh_cleanup; return 1; }
  assert_eq "$(jq -r .why "$CEL_UPDATE_DIR/hold.json")" second || { _uh_cleanup; return 1; }
  [ "$(_uh_id)" != "$old" ] || { echo "the old hold still stands"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a4: each agent that may update is told once when a hold is placed - core, the orchestrator, the lead and each lane, each
# one mail under the hold's own key.
test_a4_placing_tells_each_recipient_once() {
  _uh_fixture
  _as_owner; : >"$MAIL"
  cmd_update hold --why "quiet day" --until +2h >/dev/null 2>&1
  local id; id="$(_uh_id)"
  local r
  for r in root alpha-orch alpha-lead alpha-a1b2-implement; do
    assert_eq "$(grep -c "^send $r .* --fp update-hold-$id-placed" "$MAIL")" 1 || { echo "$r was not told once:"; cat "$MAIL"; _uh_cleanup; return 1; }
  done
  assert_eq "$(wc -l <"$MAIL")" 4 || { echo "more mail than one each:"; cat "$MAIL"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# a4: cel version says the hold in one line while it stands, and nothing while none does.
test_a4_cel_version_says_the_hold_in_one_line() {
  _uh_fixture
  local out
  _as_owner; _uh_place "quiet day" +2h
  out="$(CEL_ROOT="$_UH_REPO" "$_UH_REPO/bin/cel" version 2>&1)" || { echo "$out"; _uh_cleanup; return 1; }
  assert_eq "$(printf '%s\n' "$out" | grep -c 'update hold')" 1 || { echo "$out"; _uh_cleanup; return 1; }
  assert_contains "$out" "quiet day" || { _uh_cleanup; return 1; }
  cmd_update lift >/dev/null 2>&1
  out="$(CEL_ROOT="$_UH_REPO" "$_UH_REPO/bin/cel" version 2>&1)"
  case "$out" in *"update hold"*) echo "a line for no hold: $out"; _uh_cleanup; return 1 ;; esac
  _uh_cleanup
}

# a4: cel doctor warns while a hold stands, and says the file that cannot be read.
test_a4_doctor_warns_while_a_hold_stands() {
  _uh_fixture
  local out
  _as_owner; _uh_place "quiet day" +2h
  out="$(_uh_doctor_line 2>&1)"
  assert_contains "$out" "update hold" || { _uh_cleanup; return 1; }
  assert_contains "$out" "quiet day" || { _uh_cleanup; return 1; }
  assert_contains "$out" "cel update lift" || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# a4: cel doctor, run for real, names the hold: the line is wired into it, not only written.
test_a4_cel_doctor_names_the_hold_it_runs_beside() {
  _uh_fixture
  local out
  _as_owner; _uh_place "quiet day" +2h
  out="$(/usr/bin/timeout 170 "$_UH_REPO/bin/cel" doctor 2>&1)" || true
  assert_contains "$out" "update hold" || { echo "doctor does not name the hold"; printf '%s\n' "$out" | tail -n 5; _uh_cleanup; return 1; }
  assert_contains "$out" "quiet day" || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# a4: the dashboard's update line says the hold, where it would offer an update.
test_a4_dashboard_says_the_hold_instead_of_offering_an_update() {
  _uh_fixture
  local page port pid rc=0
  _as_owner; _uh_place "quiet day" +2h
  mkdir -p "$CEL_UPDATE_DIR"
  printf '0.3.0\n' >"$CEL_UPDATE_DIR/available"
  _dash_launch "$T/dash.log" \
    '{"name":"alpha","wsdir":"'"$T"'","port":0,"host":"127.0.0.1","repos":[],"services":[],"build":"v0.1.0 abc1234"}' \
    "$PATH" "$_UH_REPO/tools/dash/server.mjs" || { _uh_cleanup; return 1; }
  port="$DASH_PORT"; pid="$DASH_PID"
  page="$(curl -s "http://127.0.0.1:$port/")"
  kill "$pid" 2>/dev/null
  assert_contains "$page" "update held until" || { _uh_cleanup; return 1; }
  case "$page" in *"update available v0.3.0"*|*"run cel update"*) echo "still offers an update"; _uh_cleanup; return 1 ;; esac
  _uh_cleanup
}

# a5: a rollback works during a hold and says that one stands.
test_a5_rollback_works_during_a_hold_and_says_that_one_stands() {
  _uh_fixture
  local out rc=0
  cmd_update >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.2.0^{commit})" || { _uh_cleanup; return 1; }
  _as_owner; _uh_place "quiet day" +2h
  _as_script
  rc=0; out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "the rollback was refused: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" "stands" || { echo "the rollback does not say the hold stands: $out"; _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.1.0^{commit})" || { echo "the rollback did not move back"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# cel setup installs no other version of cel while a hold stands; the runtime that is the checkout's own is left alone.
test_setup_does_not_install_another_version_during_a_hold() {
  _uh_fixture
  local rc=0 out installed=0
  _as_owner; _uh_place "quiet day" +2h
  mkdir -p "$ROOT/rust" && printf '[workspace]\n' >"$ROOT/rust/Cargo.toml" # a checkout with a runtime, as setup_runtime looks for one
  . "$_UH_REPO/lib/install.sh"
  . "$_UH_REPO/lib/rex.sh" # guarded: sourced now, so setup_runtime's own source leaves the stub below in place
  rt_toolchain_install() { return 0; }
  rt_runtime_commit() { printf 'aaaaaaaaaaaa'; }
  rt_checkout_commit() { printf 'bbbbbbbbbbbb'; }
  rt_ensure() { installed=1; }
  install_disk_units() { return 0; }
  rex_log_level_units() { return 0; }
  setup_sandbox_units() { return 0; }
  setup_a2a_unit() { return 0; }
  sandbox_image_ensure() { return 0; }
  out="$(setup_runtime 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "setup installed another version under a hold: $out"; _uh_cleanup; return 1; }
  assert_eq "$installed" 0 || { _uh_cleanup; return 1; }
  rt_runtime_commit() { printf 'bbbbbbbbbbbb'; }
  rc=0; setup_runtime >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { echo "setup refused a runtime that is the checkout's own"; _uh_cleanup; return 1; }
  assert_eq "$installed" 1 || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# p1: THE LINE IS READ ONCE, before the gate, and the update runs from what it read. Under a hold each line that changes
# something is refused before anything is written, fetched or logged, and the fixture's whole home stays as it was. A pure
# look (--check, --check --agents) goes on and names the hold; a lone --rollback goes on and says that the hold stands. The
# owner is the caller of every row, so only the line or the hold itself can refuse one. @ID is the hold's id.
_uh_p1_row() { # <line> <look|rollback|refused> <what a refused row must say>
  local line="$1" class="$2" want="$3" id before out rc=0 bad=""
  local -a argv=()
  _uh_fixture
  cmd_update >/dev/null 2>&1 || { echo "setup: the box did not move to v0.2.0"; _uh_cleanup; return 1; }
  _as_owner; _uh_place "quiet day" +2h
  id="$(_uh_id)"
  line="${line//@ID/$id}"
  [ -z "$line" ] || read -ra argv <<<"$line"
  : >"$LOG"
  before="$(_uh_snap)"
  out="$(cmd_update "${argv[@]}" 2>&1)" || rc=$?
  case "$class" in
    look)
      [ "$rc" = 0 ] || bad="rc $rc, not 0"
      case "$out" in *installed*) ;; *) bad="${bad:+$bad; }the look did not run" ;; esac
      case "$out" in *"update hold"*) ;; *) bad="${bad:+$bad; }the hold is not named" ;; esac ;;
    rollback)
      [ "$rc" = 0 ] || bad="rc $rc, not 0"
      case "$out" in *stands*) ;; *) bad="${bad:+$bad; }the rollback does not say the hold stands" ;; esac
      [ "$(git -C "$ROOT" rev-parse HEAD)" = "$(git -C "$ROOT" rev-parse v0.1.0^{commit})" ] || bad="${bad:+$bad; }the rollback did not move back" ;;
    refused)
      [ "$rc" = 1 ] || bad="rc $rc, not 1"
      case "$out" in *"$want"*) ;; *) bad="${bad:+$bad; }the output lacks '$want'" ;; esac
      [ "$(_uh_snap)" = "$before" ] || bad="${bad:+$bad; }the fixture changed"
      [ ! -s "$LOG" ] || bad="${bad:+$bad; }the update ran: $(cat "$LOG")" ;;
  esac
  if [ -n "$bad" ]; then echo "[$line] ($class): $bad"; printf '%s\n' "$out" | tail -n 3; _uh_cleanup; return 1; fi
  _uh_cleanup
}
test_p1_the_table_of_lines_under_a_hold() {
  local line class want bad=0
  while IFS='|' read -r -u 3 line class want; do
    [ -n "$class" ] || continue
    _uh_p1_row "$line" "$class" "${want:-refused, nothing changed}" || bad=$((bad + 1))
  done 3<<'ROWS'
--check|look|
--check --agents|look|
--agents --check|look|
--rollback|rollback|
--despite @ID --check|refused|
--despite @ID --rollback|refused|
--check --channel release|refused|one mode per line
--rollback --components|refused|one mode per line
--check --reconcile|refused|one mode per line
--check --rollback|refused|one mode per line
--rollback --check|refused|one mode per line
--channel main --check|refused|one mode per line
--channel main|refused|
--channel release|refused|
|refused|
--skip-agents|refused|
--restart-orchestrators|refused|
--reconcile|refused|
--components|refused|
--check --skip-agents|refused|
--check --restart-orchestrators|refused|
--agents|refused|
--rollback --skip-agents|refused|
--despite 00000000|refused|
--despite|refused|needs the id of the hold
--channel|refused|want main or release
--bogus|refused|unknown argument
ROWS
  [ "$bad" = 0 ] || { echo "$bad row(s) of the table failed"; return 1; }
}

# p1: hold and lift are verbs only as the first word. With any word before them the line is an update's, and an update does not know
# them: refused before anything is done, with no hold standing. A product's lead leans on this: its guard drops an empty word
# before it judges a line, so it reads `cel update "" hold` as `cel update hold`.
test_p1_a_word_before_hold_or_lift_is_refused_and_updates_nothing() {
  _uh_fixture
  _as_agent alpha-lead
  local verb first out rc before
  before="$(_uh_snap)"
  for verb in hold lift; do
    for first in "" " " --skip-agents --restart-orchestrators --check --rollback; do
      rc=0; out="$(cmd_update "$first" "$verb" 2>&1)" || rc=$?
      assert_eq "$rc" 1 || { echo "cel update '$first' $verb went on: $out"; _uh_cleanup; return 1; }
      assert_contains "$out" "unknown argument" || { echo "cel update '$first' $verb: $out"; _uh_cleanup; return 1; }
    done
  done
  assert_eq "$(_uh_snap)" "$before" || { echo "a refused line changed something"; _uh_cleanup; return 1; }
  _uh_cleanup
}
# p1: two modes on one line are refused with no hold as well: each of --check, --rollback, --components, --reconcile and
# --channel names a mode, and a line that names two changed nothing before this rule (the last one won).
test_p1_two_modes_on_one_line_are_refused_with_no_hold() {
  _uh_fixture
  cmd_update >/dev/null 2>&1 || { _uh_cleanup; return 1; }
  local line out rc before
  before="$(_uh_snap)"
  for line in "--check --rollback" "--rollback --components" "--check --reconcile" "--check --channel release"; do
    rc=0
    # shellcheck disable=SC2086
    out="$(cmd_update $line 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "[$line] went on: $out"; _uh_cleanup; return 1; }
    assert_contains "$out" "one mode per line" || { echo "[$line]: $out"; _uh_cleanup; return 1; }
    assert_eq "$(_uh_snap)" "$before" || { echo "[$line] changed the fixture"; _uh_cleanup; return 1; }
  done
  _uh_cleanup
}

# p2: THE PASS TO THE CHILDREN. No program an update starts has CEL_UPDATE_ADMITTED: an update without a hold, and an owner's
# update in spite of one, each run a program that reports its environment, and neither shows the variable.
test_p2_no_program_an_update_starts_has_the_pass_without_a_hold() {
  _uh_fixture
  _update_reapply() { /usr/bin/env >"$T/env.out"; }
  ( cmd_update ) >/dev/null 2>&1 || { echo "the plain update failed"; _uh_cleanup; return 1; }
  [ -s "$T/env.out" ] || { echo "no program ran from the update"; _uh_cleanup; return 1; }
  assert_eq "$(grep -c '^CEL_UPDATE_ADMITTED=' "$T/env.out")" 0 || { _uh_cleanup; return 1; }
  _uh_cleanup
}
test_p2_no_program_an_owner_update_in_spite_of_a_hold_starts_has_the_pass() {
  _uh_fixture
  _as_owner; _uh_place "quiet day" +2h
  local id
  id="$(_uh_id)"
  _update_reapply() { /usr/bin/env >"$T/env.out"; }
  ( cmd_update --despite "$id" ) >/dev/null 2>&1 || { echo "the owner's update in spite of the hold failed"; _uh_cleanup; return 1; }
  [ -s "$T/env.out" ] || { echo "no program ran from the update"; _uh_cleanup; return 1; }
  assert_eq "$(grep -c '^CEL_UPDATE_ADMITTED=' "$T/env.out")" 0 || { _uh_cleanup; return 1; }
  _uh_cleanup
}
# p2: the child takes the pass off the environment as it reads it, so nothing it starts later inherits it.
test_p2_the_child_takes_the_pass_off_the_environment_as_it_reads_it() {
  _uh_fixture
  _as_owner; _uh_place "quiet day" +2h
  local seen
  seen="$( export CEL_UPDATE_ADMITTED=1; cmd_update --reconcile >/dev/null 2>&1; printf '%s' "${CEL_UPDATE_ADMITTED-unset}" )"
  assert_eq "$seen" unset || { echo "the pass is still in the environment: $seen"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# p3: TWO WHO PLACE AT ONCE. The look at the hold is made before the lock; a hold that lands between the look and the lock
# is seen under the lock and refused, as a hold that stood at the look is. The race is staged by core's placement landing
# just before the owner takes the lock.
test_p3_two_who_place_at_once_the_second_is_refused() {
  _uh_fixture
  local out rc=0 n
  eval "$(declare -f _uh_edit | sed '1s/^_uh_edit /_uh_edit_real /')"
  _uh_edit() {
    if [ -z "${_P3_RACED:-}" ]; then _P3_RACED=1; ( _as_core; cmd_update hold --why "core got there first" --until +3h ) >/dev/null 2>&1; fi
    _uh_edit_real "$@"
  }
  _as_owner
  out="$(cmd_update hold --why "the owner's" --until +2h 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "the second hold was placed over the first: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" "a hold already stands" || { echo "$out"; _uh_cleanup; return 1; }
  assert_contains "$out" "core got there first" || { _uh_cleanup; return 1; }
  assert_eq "$(jq -r .placed_by "$CEL_UPDATE_DIR/hold.json")" core || { _uh_cleanup; return 1; }
  n="$(grep -c '"event":"placed"' "$CEL_UPDATE_DIR/hold-history.jsonl")"
  assert_eq "$n" 1 || { echo "$n placed lines"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# p4: AN UPDATE IN SPITE OF A HOLD IS RECORDED WHETHER OR NOT THE PLANE MOVES. With nothing to pull the update still runs its
# reconcile pass, which changes the box (agent programs, sandbox units), so it is recorded too, with the same version as from
# and to.
test_p4_an_update_in_spite_of_a_hold_is_recorded_when_nothing_moves_on_the_release_channel() {
  _uh_fixture
  cmd_update >/dev/null 2>&1 || { _uh_cleanup; return 1; } # the box at v0.2.0: current, nothing to pull
  _as_owner; _uh_place "quiet day" +2h
  local id rc=0 line
  id="$(_uh_id)"
  _update_reconcile() { printf 'reconcile\n' >>"$LOG"; }
  ( cmd_update --despite "$id" ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { echo "the owner's update went refused"; _uh_cleanup; return 1; }
  assert_contains "$(cat "$LOG")" reconcile || { echo "the update did not reconcile"; _uh_cleanup; return 1; }
  line="$(grep '"event":"despite"' "$CEL_UPDATE_DIR/hold-history.jsonl")" || { echo "no despite line"; _uh_cleanup; return 1; }
  assert_eq "$(jq -r .id <<<"$line")" "$id" || { _uh_cleanup; return 1; }
  [ -n "$(jq -r .from <<<"$line")" ] && [ "$(jq -r .from <<<"$line")" = "$(jq -r .to <<<"$line")" ] \
    || { echo "from and to differ or are empty: $line"; _uh_cleanup; return 1; }
  _uh_cleanup
}
test_p4_an_update_in_spite_of_a_hold_is_recorded_when_nothing_moves_on_the_main_channel() {
  _uh_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  git -C "$ROOT" reset -q --hard origin/main # the box at origin/main: nothing to pull
  _as_owner; _uh_place "quiet day" +2h
  local id rc=0 line
  id="$(_uh_id)"
  _update_reconcile() { printf 'reconcile\n' >>"$LOG"; }
  ( cmd_update --despite "$id" ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { echo "the owner's update went refused"; _uh_cleanup; return 1; }
  assert_contains "$(cat "$LOG")" reconcile || { _uh_cleanup; return 1; }
  line="$(grep '"event":"despite"' "$CEL_UPDATE_DIR/hold-history.jsonl")" || { echo "no despite line"; _uh_cleanup; return 1; }
  [ -n "$(jq -r .from <<<"$line")" ] && [ "$(jq -r .from <<<"$line")" = "$(jq -r .to <<<"$line")" ] \
    || { echo "from and to differ or are empty: $line"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# p5: THE DASHBOARD'S END. A hold can run for days: its end is shown with the date when it is not today, in the box's zone,
# and as the time alone when it is.
_uh_p5_page() { # <end, epoch seconds> -> the dashboard page, with a hold placed by the owner that ends then
  local page
  mkdir -p "$CEL_UPDATE_DIR"
  jq -nc --argjson e "$1" --arg u "$(date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ)" \
    '{id: "0123abcd", placed_at: "2026-12-28T00:00:00Z", placed_by: "owner", placed_as: "", why: "quiet day", until: $u, until_epoch: $e}' \
    >"$CEL_UPDATE_DIR/hold.json"
  _dash_launch "$T/dash.log" \
    '{"name":"alpha","wsdir":"'"$T"'","port":0,"host":"127.0.0.1","repos":[],"services":[],"build":"v0.1.0 abc1234"}' \
    "$PATH" "$_UH_REPO/tools/dash/server.mjs" || return 1
  page="$(curl -s "http://127.0.0.1:$DASH_PORT/")"
  _dash_stop_group "$DASH_PID"
  printf '%s' "$page"
}
test_p5_the_dashboard_says_the_date_when_the_hold_ends_another_day() {
  _uh_fixture
  local e page
  e=$(( $(date +%s) + 3 * 86400 ))
  page="$(_uh_p5_page "$e")" || { echo "the dashboard did not start"; _uh_cleanup; return 1; }
  assert_contains "$page" "update held until $(date -d "@$e" '+%Y-%m-%d %H:%M')" || { echo "no date on a hold ending in three days"; _uh_cleanup; return 1; }
  _uh_cleanup
}
test_p5_the_dashboard_says_only_the_time_when_the_hold_ends_today() {
  _uh_fixture
  local e page
  e="$(date -d 'today 23:59:59' +%s)"
  page="$(_uh_p5_page "$e")" || { echo "the dashboard did not start"; _uh_cleanup; return 1; }
  assert_contains "$page" "update held until 23:59" || { echo "no time on a hold ending today"; _uh_cleanup; return 1; }
  case "$page" in *"update held until $(date +%Y-%m-%d)"*) echo "a date on a hold ending today"; _uh_cleanup; return 1 ;; esac
  _uh_cleanup
}

# p6: A ROLLBACK TO A BUILD THAT KNOWS NO HOLD. The build a rollback goes back to has no lib/update-hold.sh, and a hold stands:
# the rollback goes on under the hold (rc 0, the plane moves), each agent that may update is told once BEFORE the move, and the
# rollback's last line says the hold is no longer kept.
test_p6_a_rollback_to_a_build_without_the_hold_file_is_told_before_the_move_and_said_last() {
  _uh_fixture
  cmd_update >/dev/null 2>&1 || { _uh_cleanup; return 1; } # v0.2.0; its previous, v0.1.0, has no lib/update-hold.sh
  _as_owner; _uh_place "quiet day" +2h
  local id out rc=0
  id="$(_uh_id)"
  : >"$MAIL"
  eval "$(declare -f _update_move | sed '1s/^_update_move /_update_move_real /')"
  _update_move() { cp "$MAIL" "$T/mail.at-move"; _update_move_real "$@"; }
  _as_script
  out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "the rollback was refused: $out"; _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.1.0^{commit})" || { echo "the rollback did not move"; _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$id-rollback" "$T/mail.at-move")" 4 || { echo "not each told once before the move:"; cat "$T/mail.at-move"; _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$id-rollback" "$MAIL")" 4 || { echo "told more than once:"; cat "$MAIL"; _uh_cleanup; return 1; }
  assert_contains "$(_uh_last "$out")" "no longer kept by cel" || { echo "the last line: $(_uh_last "$out")"; _uh_cleanup; return 1; }
  assert_contains "$(_uh_last "$out")" "do not run cel update until" || { _uh_cleanup; return 1; }
  _uh_cleanup
}
# p6: a previous build that has the hold file: the rollback says nothing of the kind and tells nobody.
test_p6_a_rollback_to_a_build_with_the_hold_file_says_nothing_and_tells_nobody() {
  _UH_PREV_HAS_HOLD=1 _uh_fixture
  cmd_update >/dev/null 2>&1 || { _uh_cleanup; return 1; }
  _as_owner; _uh_place "quiet day" +2h
  local out rc=0
  : >"$MAIL"
  _as_script
  out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.1.0^{commit})" || { _uh_cleanup; return 1; }
  case "$out" in *"no longer kept"*) echo "said for a build that knows holds: $out"; _uh_cleanup; return 1 ;; esac
  [ ! -s "$MAIL" ] || { echo "mail for a build that knows holds: $(cat "$MAIL")"; _uh_cleanup; return 1; }
  _uh_cleanup
}
# p6: an unreadable hold file at a rollback to a build without the file: told as unreadable, once each, and said last.
test_p6_an_unreadable_hold_rolled_back_to_a_build_without_the_file_is_told_and_said_last() {
  _uh_fixture
  cmd_update >/dev/null 2>&1 || { _uh_cleanup; return 1; }
  mkdir -p "$CEL_UPDATE_DIR" && printf 'not a hold\n' >"$CEL_UPDATE_DIR/hold.json"
  : >"$MAIL"
  local out rc=0
  _as_script
  out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _uh_cleanup; return 1; }
  assert_eq "$(grep -c 'fp update-hold-unreadable-rollback' "$MAIL")" 4 || { echo "not each told once: $(cat "$MAIL")"; _uh_cleanup; return 1; }
  assert_contains "$(_uh_last "$out")" "cannot be read" || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# p7: A HOLD PLACED WHILE AN UPDATE RUNS. The update reads the hold at its start; the build takes minutes. The last look before the
# plane moves, under the switch lock, refuses a hold that stands then (nothing moved; what was built stays), and lets an accepted
# --despite of this hold through. The build is stubbed: nothing is compiled or installed.
_uh_p7_stub_build() { # <what the build does, as a shell command>: the runtime steps of the move, with the build's own work replaced
  eval "rt_build() { $1; return 0; }"
  rt_install_folder() { return 0; }
  rt_switch() { return 0; }
}
test_p7_a_hold_placed_while_an_update_builds_stops_it_before_the_plane_moves() {
  _uh_fixture
  _uh_p7_stub_build '( _as_core; cmd_update hold --why "core'"'"'s quiet day" --until +3h ) >/dev/null 2>&1'
  _as_owner
  local out rc=0 head
  head="$(git -C "$ROOT" rev-parse HEAD)"
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "the update went on under a hold placed during it: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" "placed while this update ran" || { echo "$out"; _uh_cleanup; return 1; }
  assert_contains "$out" "what was fetched or built stays in place" || { _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$head" || { echo "the plane moved"; _uh_cleanup; return 1; }
  [ ! -s "$LOG" ] || { echo "the update ran past the refusal: $(cat "$LOG")"; _uh_cleanup; return 1; }
  _uh_cleanup
}
test_p7_an_accepted_despite_is_stopped_by_a_second_hold_placed_during_the_update() {
  _uh_fixture
  _as_owner; _uh_place "first" +2h
  local id1 out rc=0 head
  id1="$(_uh_id)"
  _uh_p7_stub_build '( _as_core; cmd_update lift; cmd_update hold --why "second" --until +3h ) >/dev/null 2>&1'
  head="$(git -C "$ROOT" rev-parse HEAD)"
  _as_owner
  out="$(cmd_update --despite "$id1" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "the update went on past a second hold: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" "second" || { echo "$out"; _uh_cleanup; return 1; }
  assert_eq "$(jq -r .why "$CEL_UPDATE_DIR/hold.json")" second || { _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$head" || { echo "the plane moved"; _uh_cleanup; return 1; }
  _uh_cleanup
}
test_p7_an_unreadable_hold_file_at_the_move_stops_it() {
  _uh_fixture
  _uh_p7_stub_build 'mkdir -p "$CEL_UPDATE_DIR"; printf "not a hold\n" >"$CEL_UPDATE_DIR/hold.json"'
  _as_owner
  local out rc=0 head
  head="$(git -C "$ROOT" rev-parse HEAD)"
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "the update went on past an unreadable hold: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" "cannot be read" || { echo "$out"; _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$head" || { _uh_cleanup; return 1; }
  _uh_cleanup
}
test_p7_a_hold_placed_after_the_move_does_not_stop_the_update() {
  _uh_fixture
  _update_reapply() { ( _as_core; cmd_update hold --why "after the move" --until +3h ) >/dev/null 2>&1; printf 'reapply\n' >>"$LOG"; }
  _as_owner
  local rc=0
  cmd_update >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { echo "a hold placed after the move stopped the update"; _uh_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse v0.2.0^{commit})" || { echo "the update did not finish"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# p7: AN UPDATE THAT CHANGED NOTHING KEEPS THE WAY BACK. `previous` is what the one repair a hold allows, a rollback, returns to. An
# update stopped at the last look, one whose build fails and one whose move fails leave it as it was; one that moves writes it.
_uh_p7_keeps_way_back() { # <what the case is> <the build, as a shell command> [the runtime switch's status]
  _uh_fixture
  local rc=0 out
  _uh_p7_stub_build "$2"
  [ -z "${3:-}" ] || eval "rt_switch() { return $3; }"
  mkdir -p "$CEL_UPDATE_DIR" && printf 'the-last-good-build\n' >"$CEL_UPDATE_DIR/previous"
  _as_owner
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$1: the update went on: $out"; _uh_cleanup; return 1; }
  assert_eq "$(cat "$CEL_UPDATE_DIR/previous")" the-last-good-build || { echo "$1: the way back is lost"; _uh_cleanup; return 1; }
  rm -f "$CEL_UPDATE_DIR/previous" "$CEL_UPDATE_DIR/hold.json"
  rc=0; cmd_update >/dev/null 2>&1 || rc=$?
  [ ! -e "$CEL_UPDATE_DIR/previous" ] || { echo "$1: a box with no way back got one that names itself"; _uh_cleanup; return 1; }
  _uh_cleanup
}
test_p7_an_update_stopped_by_a_hold_keeps_the_way_back() {
  _uh_p7_keeps_way_back "stopped by a hold" '( _as_core; cmd_update hold --why "quiet" --until +3h ) >/dev/null 2>&1'
}
test_p7_an_update_whose_build_fails_keeps_the_way_back() {
  _uh_p7_keeps_way_back "a failed build" 'return 1'
}
test_p7_an_update_whose_runtime_switch_fails_keeps_the_way_back() {
  _uh_p7_keeps_way_back "a failed switch" ':' 1
}
test_p7_an_update_that_moves_writes_the_way_back() {
  _uh_fixture
  _uh_p7_stub_build ':'
  local before; before="$(git -C "$ROOT" rev-parse HEAD)"
  mkdir -p "$CEL_UPDATE_DIR" && printf 'the-last-good-build\n' >"$CEL_UPDATE_DIR/previous"
  _as_owner
  cmd_update >/dev/null 2>&1 || { echo "the update failed"; _uh_cleanup; return 1; }
  assert_eq "$(cat "$CEL_UPDATE_DIR/previous")" "$before" || { _uh_cleanup; return 1; }
  _uh_cleanup
}
# p7: an update in spite of a hold that another hold then stops did not happen: the history has no line for it.
test_p7_an_update_in_spite_that_is_stopped_is_not_recorded_as_one() {
  _uh_fixture
  _as_owner; _uh_place "first" +2h
  local id1 rc=0; id1="$(_uh_id)"
  _uh_p7_stub_build '( _as_core; cmd_update lift; cmd_update hold --why "second" --until +3h ) >/dev/null 2>&1'
  _as_owner
  cmd_update --despite "$id1" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || { _uh_cleanup; return 1; }
  assert_eq "$(grep -c '"event":"despite"' "$CEL_UPDATE_DIR/hold-history.jsonl")" 0 || { cat "$CEL_UPDATE_DIR/hold-history.jsonl"; _uh_cleanup; return 1; }
  _uh_cleanup
}
# p7: with nothing to move the update goes on to the agent programs, so it takes the same last look first, on both channels.
test_p7_a_hold_placed_during_an_update_with_nothing_to_move_stops_it() {
  local ch out rc
  for ch in release main; do
    _uh_fixture
    _update_agent_side() { printf 'agent-side\n' >>"$LOG"; }
    _update_reconcile() { printf 'reconcile\n' >>"$LOG"; }
    if [ "$ch" = release ]; then
      cel_latest_remote_version() { ( _as_core; cmd_update hold --why "quiet" --until +3h ) >/dev/null 2>&1; printf '0.1.0'; }
    else
      _update_channel() { printf main; }
      cel_commits_behind_main() { ( _as_core; cmd_update hold --why "quiet" --until +3h ) >/dev/null 2>&1; printf 0; }
    fi
    _as_owner
    rc=0; out="$(cmd_update 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "$ch: the update went on: $out"; _uh_cleanup; return 1; }
    assert_contains "$out" "placed while this update ran" || { echo "$ch: $out"; _uh_cleanup; return 1; }
    [ ! -s "$LOG" ] || { echo "$ch: it ran past the refusal: $(cat "$LOG")"; _uh_cleanup; return 1; }
    _uh_cleanup
  done
}

# p8: THE HOLD'S COUNTS ARE DECIMAL. +08h is eight hours and +010h ten (a leading zero was read as octal).
test_p8_the_counts_are_decimal_in_hours_and_days() {
  _uh_fixture
  local now
  now="$(_uh_now)"
  assert_eq "$(_uh_parse_until +08h)" $((now + 8 * 3600)) || { _uh_cleanup; return 1; }
  assert_eq "$(_uh_parse_until +010h)" $((now + 10 * 3600)) || { _uh_cleanup; return 1; }
  assert_eq "$(_uh_parse_until +08d)" $((now + 8 * 86400)) || { _uh_cleanup; return 1; }
  assert_eq "$(_uh_parse_until +010d)" $((now + 10 * 86400)) || { _uh_cleanup; return 1; }
  assert_eq "$(_uh_parse_until +0h)" "$now" || { _uh_cleanup; return 1; }
  _as_owner
  cmd_update hold --why "ten hours" --until +010h >/dev/null 2>&1 || { echo "a +010h hold was refused"; _uh_cleanup; return 1; }
  assert_eq "$(jq -r .until_epoch "$CEL_UPDATE_DIR/hold.json")" $((now + 10 * 3600)) || { _uh_cleanup; return 1; }
  _uh_cleanup
}

# p8: AN UNWRITABLE HISTORY does not fail a change: the hold file is what counts. Placed, lifted and ended, each is in place,
# told to the agents, and the history's failure is said.
test_p8_an_unwritable_history_is_said_and_the_hold_still_stands_placed_lifted_and_ended() {
  _uh_fixture
  mkdir -p "$CEL_UPDATE_DIR" && mkdir "$(_uh_history_file)" # the history file is a directory: every append fails
  _as_owner
  local out rc=0 id now
  out="$(cmd_update hold --why "quiet day" --until +2h 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "placing failed: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" "history" || { echo "the history failure is not said: $out"; _uh_cleanup; return 1; }
  id="$(_uh_id)"
  assert_eq "$(jq -r .placed_by "$CEL_UPDATE_DIR/hold.json")" owner || { _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$id-placed" "$MAIL")" 4 || { echo "placed not told to each: $(cat "$MAIL")"; _uh_cleanup; return 1; }
  rc=0; out="$(cmd_update lift 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "lifting failed: $out"; _uh_cleanup; return 1; }
  [ ! -e "$CEL_UPDATE_DIR/hold.json" ] || { echo "the lift left the hold"; _uh_cleanup; return 1; }
  assert_contains "$out" "history" || { _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$id-lifted" "$MAIL")" 4 || { echo "lifted not told to each"; _uh_cleanup; return 1; }
  _as_owner; cmd_update hold --why "ends" --until +2h >/dev/null 2>&1
  id="$(_uh_id)"; now="$(_uh_now)"
  out="$(CEL_UPDATE_HOLD_NOW=$((now + 3 * 3600)) _update_hold_sweep 2>&1)"
  [ ! -e "$CEL_UPDATE_DIR/hold.json" ] || { echo "the ended hold is still there"; _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$id-ended" "$MAIL")" 4 || { echo "ended not told to each"; _uh_cleanup; return 1; }
  assert_contains "$out" "history" || { echo "$out"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# p8: A LIFT THAT FINDS ANOTHER HOLD STANDING says so and tells no lift: the hold it named was lifted by someone else while the
# look was made, and a newer one is in its place.
test_p8_a_lift_that_finds_another_hold_standing_tells_no_lift() {
  _uh_fixture
  _as_owner; _uh_place "first" +2h
  local id1 out rc=0
  id1="$(_uh_id)"
  eval "$(declare -f _uh_edit | sed '1s/^_uh_edit /_uh_edit_real /')"
  _uh_edit() {
    if [ -z "${_P8_RACED:-}" ]; then _P8_RACED=1; ( _as_core; cmd_update lift; cmd_update hold --why "second" --until +3h ) >/dev/null 2>&1; fi
    _uh_edit_real "$@"
  }
  _as_owner
  out="$(cmd_update lift 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "the lift of a hold that is gone went through: $out"; _uh_cleanup; return 1; }
  assert_contains "$out" "not lifted" || { echo "$out"; _uh_cleanup; return 1; }
  assert_eq "$(jq -r .why "$CEL_UPDATE_DIR/hold.json")" second || { _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$id1-lifted" "$MAIL")" 4 || { echo "a lift was told for the hold that was not lifted here:"; cat "$MAIL"; _uh_cleanup; return 1; }
  _uh_cleanup
}
# p8: AN END THAT FINDS A NEWER HOLD STANDING tells no "ended": the expired hold it named was replaced while the sweep looked.
test_p8_an_end_that_finds_a_newer_hold_standing_tells_no_ended() {
  _uh_fixture
  _as_owner; _uh_place "first" +2h
  local id1 now
  id1="$(_uh_id)"; now="$(_uh_now)"
  eval "$(declare -f _uh_edit | sed '1s/^_uh_edit /_uh_edit_real /')"
  _uh_edit() {
    if [ -z "${_P8_RACED:-}" ]; then _P8_RACED=1; rm -f "$CEL_UPDATE_DIR/hold.json"; ( _as_core; cmd_update hold --why "newer" --until +3h ) >/dev/null 2>&1; fi
    _uh_edit_real "$@"
  }
  CEL_UPDATE_HOLD_NOW=$((now + 3 * 3600)) _update_hold_sweep >/dev/null 2>&1
  assert_eq "$(jq -r .why "$CEL_UPDATE_DIR/hold.json")" newer || { echo "the newer hold went"; _uh_cleanup; return 1; }
  assert_eq "$(grep -c "fp update-hold-$id1-ended" "$MAIL")" 0 || { echo "an end was told for the hold that was replaced:"; cat "$MAIL"; _uh_cleanup; return 1; }
  _uh_cleanup
}

# p9: `cel update hold` says it when an update is running as the hold is placed: it stops before it moves the plane, or finishes
# once it has moved (lib/rt.sh _rt_update_pids names the running updates).
test_p9_placing_a_hold_while_an_update_runs_says_what_the_update_does() {
  _uh_fixture
  local out
  _rt_update_pids() { printf '4242\n'; }
  _as_owner
  out="$(cmd_update hold --why "quiet day" --until +2h 2>&1)" || true
  assert_contains "$out" "a cel update is running now" || { echo "$out"; _uh_cleanup; return 1; }
  assert_contains "$out" "stops before it does" || { _uh_cleanup; return 1; }
  assert_contains "$out" "once it is past that point, it finishes" || { _uh_cleanup; return 1; }
  _uh_cleanup
  _uh_fixture
  _rt_update_pids() { :; }
  _as_owner
  out="$(cmd_update hold --why "quiet day" --until +2h 2>&1)" || true
  case "$out" in *"a cel update is running now"*) echo "said with no update running: $out"; _uh_cleanup; return 1 ;; esac
  assert_contains "$out" "placed" || { echo "$out"; _uh_cleanup; return 1; }
  _uh_cleanup
}
