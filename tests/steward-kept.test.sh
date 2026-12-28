# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"

# THE KEPT ANSWERS OF THE TEAM SWEEP, AND THE NO-WORK LOOK OF THE PIPELINE TICK AND THE HELD LOAD (b281 part 6). Each
# kept input is tested alone: changing it makes the step read again, and each of these is red when that input is left
# out of the stamp (the commit names the mutations run to prove it).

_kt_iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# One fixture team, `checkout` in workspace alpha: a builder reserved 500 s before N (overdue at N+100), and a QA verdict
# at an older head than the candidate's. N is a second after the files were written, so a read may keep its answer.
_kt_fixture() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha/.cel/teams/checkout" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}]\n' > "$T/alpha/workspace.yaml"
  _STEWARD_STATE="$T/state"; CEL_STEWARD_STATE="$T/state"; : > "$_STEWARD_STATE"
  _STEWARD_TEAM_LIB="$T/program"; printf 'program one\n' > "$_STEWARD_TEAM_LIB"
  _STEWARD_TEAM_RESERVED_SECS=600
  _KT_DIR="$T/alpha/.cel/teams/checkout"
  _KT_H1=1111111111111111111111111111111111111111
  _KT_H2=2222222222222222222222222222222222222222
  _KT_H3=3333333333333333333333333333333333333333
  local base; base="$(date +%s)"
  printf '{"feature":"checkout","product":"bundle","lead":"bundle-orch","members":[{"alias":"bundle-checkout-builder","role":"builder","state":"reserved","created":"%s"}]}\n' \
    "$(_kt_iso $((base - 500)))" > "$_KT_DIR/team.json"
  printf '{"type":"candidate.updated","ts":"%s","data":{"repo":"widget","head":"%s"}}\n' "$(_kt_iso $((base - 900)))" "$_KT_H2" > "$_KT_DIR/events.jsonl"
  printf '[{"repo":"widget","head":"%s","role":"qa","focus":"browser","verdict":"approved","at":"%s"}]\n' \
    "$_KT_H1" "$(_kt_iso $((base - 800)))" > "$_KT_DIR/verdicts.json"
  sleep 1.1
  _KT_N="$(( $(date +%s) + 1 ))"
  # a counting read: each fresh read of the team's files is one line
  eval "$(declare -f _steward_team_read | sed '1s/.*/_kt_real_read ()/')"
  _steward_team_read() { printf 'r\n' >> "$T/reads"; _kt_real_read "$@"; }
}
_kt_reads() { [ -f "$T/reads" ] || { printf 0; return 0; }; wc -l < "$T/reads" | tr -d ' '; }
_kt_answer() { _steward_team_answer alpha "$_KT_DIR" checkout "$1"; }

# Asks at N, then at N+1 with nothing changed: one read and the same answer. Then <change...> is made, and the answer asked
# at N+2 is read again, once.
_kt_moved() {
  local before first
  _kt_answer "$_KT_N"; first="$_TEAM_OUT"; before="$(_kt_reads)"
  _kt_answer "$((_KT_N + 1))"
  [ "$(_kt_reads)" = "$before" ] && [ "$_TEAM_OUT" = "$first" ] \
    || { echo "a kept answer was read again with nothing changed" >&2; return 1; }
  "$@"
  _kt_answer "$((_KT_N + 2))"
  [ "$(_kt_reads)" = "$((before + 1))" ] \
    || { echo "the answer was not read again after the change ($(_kt_reads) reads, was $before)" >&2; return 1; }
}

test_team_answer_is_kept_while_nothing_it_reads_changes() {
  _kt_fixture || return 1
  _kt_answer "$_KT_N"; local a="$_TEAM_OUT"
  _kt_answer "$((_KT_N + 1))"
  local rc=0
  [ "$(_kt_reads)" = 1 ] || { echo "reads: $(_kt_reads)" >&2; rc=1; }
  [ "$_TEAM_OUT" = "$a" ] || rc=1
  [[ "$a" == *"stale"*"widget"* ]] || { echo "the stale verdict was not said: $a" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}

test_team_answer_is_read_again_when_team_json_changes() {
  _kt_fixture || return 1
  _kt_moved sed -i 's/"lead":"bundle-orch"/"lead":"bundle-orc"/' "$_KT_DIR/team.json"
  local rc=$?; rm -rf "$T"; return "$rc"
}
test_team_answer_is_read_again_when_verdicts_json_changes() {
  _kt_fixture || return 1
  _kt_moved bash -c "printf '[{\"repo\":\"widget\",\"head\":\"%s\",\"role\":\"qa\",\"focus\":\"browser\",\"verdict\":\"approved\",\"at\":\"2020-01-01T00:00:00Z\"}]\n' '$_KT_H2' > '$_KT_DIR/verdicts.json'"
  local rc=$?; rm -rf "$T"; return "$rc"
}
test_team_answer_is_read_again_when_verdicts_json_goes() {
  _kt_fixture || return 1
  _kt_moved rm -f "$_KT_DIR/verdicts.json"
  local rc=$?; rm -rf "$T"; return "$rc"
}
test_team_answer_is_read_again_when_events_jsonl_changes() {
  _kt_fixture || return 1
  _kt_moved bash -c "printf '{\"type\":\"candidate.updated\",\"ts\":\"2020-01-01T00:00:00Z\",\"data\":{\"repo\":\"widget\",\"head\":\"%s\"}}\n' '$_KT_H3' >> '$_KT_DIR/events.jsonl'"
  local rc=$?; rm -rf "$T"; return "$rc"
}
test_team_answer_is_read_again_when_the_program_changes() {
  _kt_fixture || return 1
  _kt_moved bash -c "printf 'program two, longer\n' > '$T/program'"
  local rc=$?; rm -rf "$T"; return "$rc"
}
test_team_answer_is_read_again_when_the_reserved_window_changes() {
  _kt_fixture || return 1
  _kt_answer "$_KT_N"; local before; before="$(_kt_reads)"
  _STEWARD_TEAM_RESERVED_SECS=900; _kt_answer "$((_KT_N + 1))"
  local rc=0; [ "$(_kt_reads)" = "$((before + 1))" ] || { echo "a changed window was not read again" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}
test_team_answer_is_read_again_when_its_state_record_goes() {
  _kt_fixture || return 1
  _kt_moved bash -c ": > '$_STEWARD_STATE'"
  local rc=$?; rm -rf "$T"; return "$rc"
}

# A reservation not yet overdue is not in the answer. It is read again at the moment it comes due (created + 600 s), and not
# a second before.
test_team_answer_is_read_again_when_a_reservation_comes_due() {
  _kt_fixture || return 1
  # the member's reservation is about 500 s old at N, and comes due 600 s after it was made
  local made=$((_KT_N - 500)) rc=0; local due=$((made + 600))
  printf '{"feature":"checkout","product":"bundle","lead":"bundle-orch","members":[{"alias":"bundle-checkout-builder","role":"builder","state":"reserved","created":"%s"}]}\n' \
    "$(_kt_iso "$made")" > "$_KT_DIR/team.json"
  # N again after this write: an answer read in the second its input changed is not kept
  sleep 1.1; _KT_N="$(( $(date +%s) + 1 ))"
  _kt_answer "$_KT_N"
  [[ "$_TEAM_OUT" != *"reserved"* ]] || { echo "a reservation not yet overdue was said" >&2; rc=1; }
  _kt_answer "$((due - 1))"; [ "$(_kt_reads)" = 1 ] || { echo "read again a second early" >&2; rc=1; }
  _kt_answer "$due"
  [[ "$_TEAM_OUT" == *"reserved"*"bundle-checkout-builder"* ]] || { echo "the due reservation was not said: $_TEAM_OUT" >&2; rc=1; }
  [ "$(_kt_reads)" = 2 ] || { echo "reads: $(_kt_reads)" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}
# Without a reservation pending, an answer is still read again an hour on at the latest.
test_team_answer_is_read_again_an_hour_on() {
  _kt_fixture || return 1
  printf '{"feature":"checkout","product":"bundle","lead":"bundle-orch","members":[{"alias":"bundle-checkout-builder","role":"builder","state":"working","created":"2020-01-01T00:00:00Z"}]}\n' \
    > "$_KT_DIR/team.json"
  sleep 1.1; _KT_N="$(( $(date +%s) + 1 ))"
  local rc=0
  _kt_answer "$_KT_N"; _kt_answer "$((_KT_N + 3599))"; [ "$(_kt_reads)" = 1 ] || { echo "read again early" >&2; rc=1; }
  _kt_answer "$((_KT_N + 3600))"; [ "$(_kt_reads)" = 2 ] || { echo "not read an hour on" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}

# A read that failed is never kept: the next ask reads again and says what that read says.
test_failed_team_read_is_never_kept() {
  _kt_fixture || return 1
  # the read runs in a subshell (the answer is its output), so the one failure is marked on disk
  _steward_team_read() {
    printf 'r\n' >> "$T/reads"
    if [ ! -e "$T/failed-once" ]; then : > "$T/failed-once"; printf 'bad\tteam.json could not be read'; else _kt_real_read "$@"; fi
  }
  local rc=0
  _kt_answer "$_KT_N"; [ "${_TEAM_OUT%%$'\t'*}" = bad ] || { echo "the failed read was not said" >&2; rc=1; }
  _kt_answer "$((_KT_N + 1))"
  [ "$(_kt_reads)" = 2 ] && [ "${_TEAM_OUT%%$'\t'*}" = lead ] \
    || { echo "a failed read was kept: reads $(_kt_reads), said ${_TEAM_OUT%%$'\n'*}" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}
test_team_answer_whose_input_is_unreadable_is_never_kept() {
  _kt_fixture || return 1
  chmod 000 "$_KT_DIR/events.jsonl"
  _kt_answer "$_KT_N"; _kt_answer "$((_KT_N + 1))"
  local rc=0; [ "$(_kt_reads)" = 2 ] || rc=1
  chmod 600 "$_KT_DIR/events.jsonl"; rm -rf "$T"; return "$rc"
}

# An input changed in the second the answer is read is not kept: a later change in that same second would leave the stamp
# as it was. Here the newest change time is the second of the read itself.
test_team_answer_read_in_the_second_its_inputs_changed_is_not_kept() {
  _kt_fixture || return 1
  local newest
  newest="$(stat -c %Z "$_KT_DIR/team.json" "$_KT_DIR/events.jsonl" "$_KT_DIR/verdicts.json" "$_STEWARD_TEAM_LIB" | sort -n | tail -1)"
  _kt_answer "$newest"; _kt_answer "$newest"
  local rc=0; [ "$(_kt_reads)" = 2 ] || rc=1
  rm -rf "$T"; return "$rc"
}

# The kept body reads back exactly as the read said it: a backslash, two spaces in a line, and the stale line's own tabs.
test_kept_team_answer_reads_back_exactly() {
  _kt_fixture || return 1
  cat > "$_KT_DIR/verdicts.json" <<JSON
[{"repo":"widget","head":"$_KT_H1","role":"qa\\\\x","focus":"a  b","verdict":"approved","at":"2020-01-01T00:00:00Z"}]
JSON
  sleep 1.1; _KT_N="$(( $(date +%s) + 1 ))"
  _kt_answer "$_KT_N"; local fresh="$_TEAM_OUT"
  _kt_answer "$((_KT_N + 1))"; local kept="$_TEAM_OUT"
  local rc=0
  [ "$(_kt_reads)" = 1 ] || rc=1
  [ "$kept" = "$fresh" ] || { echo "kept $(printf %q "$kept") fresh $(printf %q "$fresh")" >&2; rc=1; }
  [[ "$fresh" == *'qa\x'*'a  b'* ]] || { echo "the verdict was not read as written: $(printf %q "$fresh")" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}

# --- the pipeline tick: a workspace with nothing to tick is not ticked, and the shared dispatcher is not run without an
# agents file.

_kt_pipeline_fixture() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" XDG_DATA_HOME="$T/data"
  mkdir -p "$T/w1/.cel/runs" "$T/w2/.cel/runs/p/r1" "$T/w3/.cel/pipelines" "$T/w4" "$T/root/bin" "$T/data"
  printf 'workspaces:\n  w1: {path: "%s/w1"}\n  w2: {path: "%s/w2"}\n  w3: {path: "%s/w3"}\n  w4: {path: "%s/w4"}\n' \
    "$T" "$T" "$T" "$T" > "$CEL_REGISTRY"
  # a stand-in cel that logs each call with its working directory
  cat > "$T/root/bin/cel" <<SH
#!/usr/bin/env bash
printf '%s|%s\n' "\$PWD" "\$*" >> "$T/calls"
SH
  chmod +x "$T/root/bin/cel"
  CEL_ROOT="$T/root"
  : > "$T/calls"
}

test_pipeline_work_is_read_from_the_listing_alone() {
  _kt_pipeline_fixture || return 1
  local rc=0
  _steward_pipeline_work "$T/w1" && { echo "an empty runs folder was ticked" >&2; rc=1; }
  mkdir "$T/w1/.cel/runs/.x"; _steward_pipeline_work "$T/w1" || { echo "a dotted entry in runs was not ticked" >&2; rc=1; }
  rmdir "$T/w1/.cel/runs/.x"; touch "$T/w1/.cel/runs/.tick-cursor.p"
  _steward_pipeline_work "$T/w1" || { echo "a tick cursor was not ticked" >&2; rc=1; }
  rm -f "$T/w1/.cel/runs/.tick-cursor.p"
  _steward_pipeline_work "$T/w2" || { echo "a run was not ticked" >&2; rc=1; }
  _steward_pipeline_work "$T/w3" || { echo "a pipelines folder was not ticked" >&2; rc=1; }
  _steward_pipeline_work "$T/w4" && { echo "a workspace with no folders was ticked" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}

test_pipeline_runs_ticks_only_the_workspaces_with_work_and_the_dispatcher_only_with_an_agents_file() {
  _kt_pipeline_fixture || return 1
  local rc=0 got
  _steward_pipeline_runs >/dev/null 2>&1
  got="$(cat "$T/calls")"
  [[ "$got" == *"$T|a2a start-runs"* || "$got" == *"|a2a start-runs"* ]] || { echo "no a2a start-runs: $got" >&2; rc=1; }
  [ "$(grep -c 'pipeline tick$' <<<"$got" || true)" = 2 ] || { echo "ticks: $got" >&2; rc=1; }
  [[ "$got" == *"$T/w2|pipeline tick"* && "$got" == *"$T/w3|pipeline tick"* ]] || { echo "the wrong workspaces: $got" >&2; rc=1; }
  [[ "$got" != *"shared tick"* ]] || { echo "the dispatcher ran with no agents file: $got" >&2; rc=1; }
  mkdir -p "$T/data/cel/shared"; printf 'agents: []\n' > "$T/data/cel/shared/agents.yaml"
  : > "$T/calls"; _steward_pipeline_runs >/dev/null 2>&1
  [[ "$(cat "$T/calls")" == *"|shared tick"* ]] || { echo "the dispatcher did not run with an agents file: $(cat "$T/calls")" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}

# --- the held load: a workspace's folder, and a repo's identity, are each asked once however many decided PRs name them.

_kt_held_fixture() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
  mkdir -p "$T/inbox" "$T/alpha" "$T/beta"; : > "$T/asked"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"; printf 'name: beta\n' > "$T/beta/workspace.yaml"
  _STEWARD_STATE="$T/state"; : > "$_STEWARD_STATE"
  # the open decisions: three of alpha's name one repo's PRs, one of beta's names another repo's
  cmd_inbox() {
    printf '%s\n' '[alpha] {"id":"1","kind":"decision","to":"owner","title":"a","ts":"2020-01-01T00:00:00Z","prs":[{"ref":"o/widget#1"}]}' \
      '[alpha] {"id":"2","kind":"decision","to":"owner","title":"b","ts":"2020-01-01T00:00:00Z","prs":[{"ref":"o/widget#2"},{"ref":"o/widget#3"}]}' \
      '[beta] {"id":"3","kind":"decision","to":"owner","title":"c","ts":"2020-01-01T00:00:00Z","prs":[{"ref":"x/y#9"}]}'
  }
  eval "$(declare -f registry_path | sed '1s/.*/_kt_real_registry_path ()/')"
  registry_path() { printf 'registry\n' >> "$T/asked"; _kt_real_registry_path "$@"; }
  eval "$(declare -f _steward_repo_id | sed '1s/.*/_kt_real_repo_id ()/')"
  _steward_repo_id() { printf 'identity\n' >> "$T/asked"; _kt_real_repo_id "$@"; }
}
test_held_load_asks_each_workspace_and_repo_once() {
  _kt_held_fixture || return 1
  _steward_held_prs_load
  local rc=0
  [ "$(grep -c '^registry$' "$T/asked")" = 2 ] || { echo "the registry was asked $(grep -c '^registry$' "$T/asked") times" >&2; rc=1; }
  [ "$(grep -c '^identity$' "$T/asked")" = 2 ] || { echo "the identities were read $(grep -c '^identity$' "$T/asked") times" >&2; rc=1; }
  [ "${_STEWARD_HELD["o/widget#1"]:-}" = alpha ] && [ "${_STEWARD_HELD["o/widget#2"]:-}" = alpha ] \
    && [ "${_STEWARD_HELD["o/widget#3"]:-}" = alpha ] && [ "${_STEWARD_HELD["x/y#9"]:-}" = beta ] \
    && [ "${#_STEWARD_HELD[@]}" = 4 ] || { echo "held: ${!_STEWARD_HELD[*]}" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}

# THE TEAM SWEEP SAYS AND WRITES WHAT MAIN'S DOES (b281 part 6): three ticks of the sweep over one made-up box of six teams
# (an idle one, one with a stale verdict, one whose reservation is overdue, one young, one closed, one that does not parse),
# on main's code (SP_BASE: the commit this one builds on, its own lib in $T/old) and on this checkout. What it says, what it
# mails and what it records are the same; the only records here that main does not write are the kept answers' own.
_kt_team_box() { # <wsdir>: six teams in alpha, their times relative to now
  local d="$1/.cel/teams" base h6 h7
  mkdir -p "$d/idle" "$d/stale" "$d/due" "$d/young" "$d/closed" "$d/broken"
  base="$(date +%s)"
  h6=6666666666666666666666666666666666666666; h7=7777777777777777777777777777777777777777
  printf '{"feature":"idle","product":"bundle","lead":"bundle-orch","members":[{"alias":"bundle-idle-qa","role":"qa","state":"confirmed","created":"%s"}]}\n' "$(_kt_iso $((base - 9000)))" > "$d/idle/team.json"
  printf '{"type":"candidate.updated","ts":"%s","data":{"repo":"widget","head":"%s"}}\n' "$(_kt_iso $((base - 800)))" "$h7" > "$d/idle/events.jsonl"
  printf '[{"repo":"widget","head":"%s","role":"qa","focus":"browser","verdict":"approved","at":"%s"}]\n' "$h7" "$(_kt_iso $((base - 700)))" > "$d/idle/verdicts.json"
  printf '{"feature":"stale","product":"bundle","lead":"bundle-orch","members":[{"alias":"bundle-stale-qa","role":"qa","state":"working","created":"%s"}]}\n' "$(_kt_iso $((base - 9000)))" > "$d/stale/team.json"
  printf '{"type":"candidate.updated","ts":"%s","data":{"repo":"widget","head":"%s"}}\n' "$(_kt_iso $((base - 300)))" "$h7" > "$d/stale/events.jsonl"
  printf '[{"repo":"widget","head":"%s","role":"qa","focus":"browser","verdict":"approved","at":"%s"}]\n' "$h6" "$(_kt_iso $((base - 200)))" > "$d/stale/verdicts.json"
  printf '{"feature":"due","product":"bundle","lead":"bundle-orch","members":[{"alias":"bundle-due-builder","role":"builder","state":"reserved","created":"%s"}]}\n' "$(_kt_iso $((base - 7230)))" > "$d/due/team.json"
  printf '{"feature":"young","product":"bundle","lead":"bundle-orch","members":[{"alias":"bundle-young-builder","role":"builder","state":"reserved","created":"%s"}]}\n' "$(_kt_iso $((base - 120)))" > "$d/young/team.json"
  printf '{"feature":"closed","product":"bundle","lead":"bundle-orch","state":"closed","members":[{"alias":"bundle-closed-builder","role":"builder","state":"reserved","created":"%s"}]}\n' "$(_kt_iso $((base - 9000)))" > "$d/closed/team.json"
  printf 'not json' > "$d/broken/team.json"
}
_kt_team_side() { # <root> <out dir>: three sweeps of <root>'s lib in one shell: the output, the status, the mail and the state
  mkdir -p "$2"
  CEL_ROOT="$1" /bin/bash -c '
    . "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/steward.sh"
    for _i in 1 2 3; do _steward_team_sweep; done' > "$2/out" 2> "$2/err"
  printf '%s\n' "$?" > "$2/rc"
  sp_snapshot "$2"
  grep -v '^team-read/' "$2/state" > "$2/state.main" || true
}
test_team_sweep_says_and_writes_what_main_does() {
  # the suite's own fixture helpers (they refuse to load outside the runner): sp_setup needs the runtime's fixture too
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/steward-parity.sh"
  local SP_BASE=c2447826f70d5831a05f977a845f3e6baad3830b # #939, main before a team's answer was kept
  sp_setup || return 1
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  mkdir -p "$SP_FX/alpha"; printf 'name: alpha\nrepos: [{name: widget}]\n' > "$SP_FX/alpha/workspace.yaml"
  _kt_team_box "$SP_FX/alpha"
  sp_save
  _kt_team_side "$T/old" "$T/main.r"; sp_restore
  _kt_team_side "$CEL_ROOT" "$T/here.r"
  local rc=0 f
  for f in out err rc mail state.main; do
    cmp -s "$T/main.r/$f" "$T/here.r/$f" || { echo "the team sweep differs on $f:" >&2; diff "$T/main.r/$f" "$T/here.r/$f" | head -10 >&2; rc=1; }
  done
  grep -q 'has been reserved for' "$T/main.r/mail" && grep -q 'candidate is now' "$T/main.r/mail" \
    || { echo "the fixture said nothing: $(cat "$T/main.r/mail")" >&2; rc=1; }
  sp_teardown; return "$rc"
}

# --- a failed program of the team read is a failed read (b281, the reviewer's gap). Each jq the read runs is made to fail
# once, after printing a partial line: the pass says `bad`, keeps nothing, and the next pass says what the read says with
# nothing failing. The events jq is the one an unread file would make a normal answer of (its failure read as no events).
_KT_REAL_JQ="$(command -v jq)"
_kt_jq_stub() { # <pattern>: the next jq whose arguments hold <pattern> prints a partial line and exits 1, once
  mkdir -p "$T/stub"
  printf '%s' "$1" > "$T/stub/pattern"; : > "$T/stub/armed"
  cat > "$T/stub/jq" <<'SH'
#!/bin/bash
pattern="$(< "$T/stub/pattern")"
case "$*" in
  *"$pattern"*)
    if [ -e "$T/stub/armed" ]; then rm -f "$T/stub/armed"; printf 'lead\tpartial\n'; exit 1; fi ;;
esac
exec "$_KT_REAL_JQ" "$@"
SH
  chmod +x "$T/stub/jq"
  export _KT_REAL_JQ T
  PATH="$T/stub:$PATH"; export PATH
}
_kt_jq_fails_once() { # <pattern>
  _kt_fixture || return 1
  local full ref rc=0
  full="$(_kt_real_read "$_KT_DIR" checkout "$_KT_N")"
  ref="$(printf '%s\n' "$full" | grep -v '^until')"
  _kt_jq_stub "$1"
  _kt_answer "$_KT_N"
  [ "${_TEAM_OUT%%$'\t'*}" = bad ] || { echo "$1: the failed read was not said as bad: $(printf %q "$_TEAM_OUT")" >&2; rc=1; }
  _steward_team_recorded "team-read/alpha/checkout" && { echo "$1: a failed read was kept" >&2; rc=1; }
  _kt_answer "$((_KT_N + 1))"
  [ "$_TEAM_OUT" = "$ref" ] || { echo "$1: the second pass does not say what the read says: $(printf %q "$_TEAM_OUT")" >&2; rc=1; }
  _steward_team_recorded "team-read/alpha/checkout" || { echo "$1: the good read was not kept" >&2; rc=1; }
  [ ! -e "$T/stub/armed" ] || { echo "$1: the failure never ran" >&2; rc=1; }
  rm -rf "$T"; return "$rc"
}
test_team_read_says_bad_and_keeps_nothing_when_the_team_jq_fails() { _kt_jq_fails_once "/team.json"; }
test_team_read_says_bad_and_keeps_nothing_when_the_verdicts_jq_fails() { _kt_jq_fails_once 'if type == "array"'; }
test_team_read_says_bad_and_keeps_nothing_when_the_events_jq_fails() { _kt_jq_fails_once "events.jsonl"; }
test_team_read_says_bad_and_keeps_nothing_when_the_main_jq_fails() { _kt_jq_fails_once "--arg feature"; }
