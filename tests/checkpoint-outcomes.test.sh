# shellcheck shell=bash
# THE OUTCOME READ'S ORDER AND KEEPING (lib/checkpoint.sh _checkpoint_outcomes, b149). The record's calls are made here
# by hand and the forge is a stub: what is under test is which call is read first, and what a run keeps.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/checkpoint.sh"

# Eight calls of widget, called a day apart, the oldest first. PRs 1-4 never got an outcome and were never tried; PRs 5-8
# have an outcome that is not final yet, tried longest ago.
_ob_ws() {
  T="$(mktemp -d)"; mkdir -p "$T/.cel/checkpoint"
  F="$T/.cel/checkpoint/widget.jsonl"
  local n at base
  base="$(date -u +%s)"
  for n in 1 2 3 4 5 6 7 8; do
    at="$(date -u -d "@$((base - (10 - n) * 86400))" +%Y-%m-%dT%H:%M:%SZ)"
    jq -nc --argjson n "$n" --arg at "$at" '{kind: "call", id: "widget#\($n)@h\($n)", at: $at, repo: "widget", pr: $n,
      head: "h\($n)", base: "main", call: "land"}' >> "$F"
    [ "$n" -lt 5 ] || jq -nc --argjson n "$n" '{kind: "outcome", id: "widget#\($n)@h\($n)", repo: "widget", pr: $n,
      head: "h\($n)", at: "2026-01-01T00:00:00Z", outcome: "land", happened: "landed unchanged", final: false,
      evidence: [], merged_at: "2026-01-01T00:00:00Z", merged_head: "h\($n)"}' >> "$F"
  done
  jq -nc '{"widget#5@h5": 10, "widget#6@h6": 20, "widget#7@h7": 30, "widget#8@h8": 40}' > "$T/.cel/checkpoint/.labels-checked.json"
  _ck_fetch_base() { return 0; }
}

# The calls never tried, with no outcome, are read first and in turn, oldest first. The run ends at the third read (a read
# that ran out of the run's time), so the order is what is asserted, not how long a read takes on this box.
test_outcomes_read_a_backlog_larger_than_one_run_oldest_first_never_read_calls_first() {
  _ob_ws
  checkpoint_outcome() {
    jq -r .pr <<<"$2" >> "$T/read.log"
    [ "$(wc -l < "$T/read.log")" -lt 3 ] || return 2
    jq -nc '{outcome: "land", happened: "landed unchanged", final: false, evidence: [], merged_at: "2026-01-01T00:00:00Z", merged_head: null}'
  }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 30))" "$F" >/dev/null 2>&1
  assert_eq "$(paste -sd' ' "$T/read.log")" "1 2 3" \
    || { echo "read: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Seven calls of widget with an outcome that is not final, tried a day or more ago (PRs 1-7), and PR 8 with no outcome, tried a
# minute ago. Every read in these tests fails, so the order of the reads is what the run shows.
_ob_known() {
  T="$(mktemp -d)"; mkdir -p "$T/.cel/checkpoint"
  F="$T/.cel/checkpoint/widget.jsonl"
  local n at marks now
  now="$EPOCHSECONDS"
  for n in 1 2 3 4 5 6 7 8; do
    at="$(date -u -d "@$((now - (10 - n) * 86400))" +%Y-%m-%dT%H:%M:%SZ)"
    jq -nc --argjson n "$n" --arg at "$at" '{kind: "call", id: "widget#\($n)@h\($n)", at: $at, repo: "widget", pr: $n,
      head: "h\($n)", base: "main", call: "land"}' >> "$F"
    [ "$n" -eq 8 ] || jq -nc --argjson n "$n" '{kind: "outcome", id: "widget#\($n)@h\($n)", repo: "widget", pr: $n,
      head: "h\($n)", at: "2026-01-01T00:00:00Z", outcome: "land", happened: "landed unchanged", final: false,
      evidence: [], merged_at: "2026-01-01T00:00:00Z", merged_head: "h\($n)"}' >> "$F"
  done
  marks='{}'
  for n in 1 2 3 4 5 6 7; do
    marks="$(jq -c --arg id "widget#$n@h$n" --argjson t "$((now - 86400 - n))" '. + {($id): $t}' <<<"$marks")"
  done
  marks="$(jq -c --argjson t "$((now - 60))" '. + {"widget#8@h8": $t}' <<<"$marks")"
  printf '%s\n' "$marks" > "$T/.cel/checkpoint/.labels-checked.json"
  _ck_fetch_base() { return 0; }
}

# A NO-OUTCOME CALL TRIED RECENTLY IS READ AFTER THE KNOWN OUTCOMES THAT ARE DUE: PR 8 has no outcome and its read failed a minute
# ago, so on the next run it comes after PRs 1-7, whose re-checks are due.
test_outcomes_a_no_outcome_call_tried_recently_is_read_after_the_known_outcomes_that_are_due() {
  _ob_known
  checkpoint_outcome() {
    jq -r .pr <<<"$2" >> "$T/read.log"
    return 1
  }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 30))" "$F" >/dev/null 2>&1
  assert_eq "$(tail -n 1 "$T/read.log")" 8 \
    || { echo "read: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CALL THAT KEEPS TIMING OUT DOES NOT HOLD BACK A DUE RE-CHECK: PR 8 has no outcome and its read hung in the last run (it sleeps past
# the read's limit, then runs out, as a forge read does). PR 1-7's re-checks are due. On the next run those re-checks are read first,
# least recently tried first, and PR 8 comes last - the run does not stop at PR 8 before any re-check is read.
test_outcomes_a_hanging_no_outcome_call_tried_in_the_last_run_does_not_hold_back_a_due_recheck() {
  _ob_known
  checkpoint_outcome() {
    jq -r .pr <<<"$2" >> "$T/read.log"
    [ "$(jq -r .pr <<<"$2")" = 8 ] || return 1
    sleep 1
    return 2
  }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 30))" "$F" >/dev/null 2>&1
  assert_eq "$(paste -sd' ' "$T/read.log")" "7 6 5 4 3 2 1 8" \
    || { echo "read: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CALL WITH A KNOWN OUTCOME IS NOT READ AGAIN WITHIN THE RECHECK INTERVAL: PR 3 was tried a minute ago, so the run reads the
# other seven calls and not PR 3.
test_outcomes_a_known_outcome_tried_within_the_recheck_interval_is_not_read_again() {
  _ob_known
  jq -c --argjson t "$((EPOCHSECONDS - 60))" '. + {"widget#3@h3": $t}' "$T/.cel/checkpoint/.labels-checked.json" \
    > "$T/marks.json" && mv "$T/marks.json" "$T/.cel/checkpoint/.labels-checked.json"
  checkpoint_outcome() {
    jq -r .pr <<<"$2" >> "$T/read.log"
    return 1
  }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 30))" "$F" >/dev/null 2>&1
  assert_eq "$(grep -cx 3 "$T/read.log")" 0 \
    || { echo "PR 3 was read again: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
  assert_eq "$(wc -l < "$T/read.log")" 7 || { echo "read: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A READ IS NOT STARTED WITH LESS TIME THAN A FORGE READ NEEDS: with two seconds left no read starts, and no call spends its try.
test_outcomes_a_read_is_not_started_with_less_time_than_it_needs_and_spends_no_try() {
  _ob_known
  local before
  before="$(jq -c . "$T/.cel/checkpoint/.labels-checked.json")"
  checkpoint_outcome() {
    jq -r .pr <<<"$2" >> "$T/read.log"
    return 1
  }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 2))" "$F" >/dev/null 2>&1
  [ ! -e "$T/read.log" ] || { echo "a read started with two seconds left: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -c . "$T/.cel/checkpoint/.labels-checked.json")" "$before" \
    || { echo "a try was spent with no read"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A RUN KILLED DURING A READ KEEPS ITS TRY: the call's try is on disk before its read starts, so the next run reads another
# call first - the killed call goes to the back of its group. (Killing the run is what a step that is stopped, or a box that goes down,
# does to a read that hangs.)
test_outcomes_a_run_killed_during_a_read_keeps_its_try_and_the_next_run_reads_another_first() {
  _ob_ws
  checkpoint_outcome() {
    jq -r .pr <<<"$2" >> "$T/read.log"
    kill -9 "$(cat "$T/loop.pid")" "$BASHPID" 2>/dev/null
  }
  ( echo "$BASHPID" > "$T/loop.pid"; _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 30))" "$F" ) >/dev/null 2>&1 || true
  assert_eq "$(paste -sd' ' "$T/read.log")" "1" || { echo "the killed run read: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r --arg id "widget#1@h1" 'has($id)' "$T/.cel/checkpoint/.labels-checked.json")" true \
    || { echo "the call read when the run was killed has no try on record"; rm -rf "$T"; return 1; }
  # SIGKILL leaves the run's scratch file; no later run can have a live one that old, so the next run sweeps it
  assert_eq "$(find "$T/.cel/checkpoint" -name '.labels-checked.json.out.*' | wc -l | tr -d ' ')" 1 \
    || { echo "a killed run left no scratch file to sweep later"; rm -rf "$T"; return 1; }
  find "$T/.cel/checkpoint" -name '.labels-checked.json.out.*' -exec touch -d '2 hours ago' {} +
  : > "$T/read.log"
  checkpoint_outcome() {
    jq -r .pr <<<"$2" >> "$T/read.log"
    jq -nc '{outcome: "land", happened: "landed unchanged", final: false, evidence: [], merged_at: "2026-01-01T00:00:00Z", merged_head: null}'
  }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 30))" "$F" >/dev/null 2>&1
  assert_eq "$(head -n 1 "$T/read.log")" 2 \
    || { echo "the next run read $(head -n 1 "$T/read.log") first: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
  assert_eq "$(find "$T/.cel/checkpoint" -name '.labels-checked.json.out.*' | wc -l | tr -d ' ')" 0 \
    || { echo "the next run left a killed run's scratch file behind"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Each outcome is kept as it is read, so a run that is killed keeps what it read.
test_outcomes_each_one_is_kept_as_it_is_read() {
  _ob_ws
  checkpoint_outcome() {
    if [ "$(jq -r .pr <<<"$2")" = 2 ]; then
      jq -c 'select(.kind == "outcome" and .pr == 1)' "$F" | wc -l > "$T/kept-before-second"
    fi
    jq -nc '{outcome: "land", happened: "landed unchanged", final: false, evidence: [], merged_at: "2026-01-01T00:00:00Z", merged_head: null}'
  }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 30))" "$F" >/dev/null 2>&1
  assert_eq "$(cat "$T/kept-before-second")" 1 \
    || { echo "the first outcome was not kept before the second read"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A KNOWN OUTCOME WHOSE RE-CHECK IS NOT DUE IS PASSED BY IN THE RUN'S SORT, NOT ONE CALL AT A TIME: 320 such calls, each tried a
# minute ago, take no read and well under two seconds (a run's share is about 20 s, and skipping them one by one took a third of
# it). Their marks are kept, due or not.
test_outcomes_large_marks() {
  local T F seen
  T="$(mktemp -d)"; mkdir -p "$T/.cel/checkpoint"; F="$T/.cel/checkpoint/widget.jsonl"; seen="${F%/*}/.labels-checked.json"
  jq -nc --arg at "$(_ck_iso)" 'range(5000) | "widget#\(.)@0123456789012345678901234567890123456789" as $id | {kind:"call",id:$id,at:$at}, {kind:"outcome",id:$id,final:false,at:$at}' > "$F"
  jq -sc --argjson now "$EPOCHSECONDS" 'reduce .[] as $c ({obsolete:1}; .[$c.id]=$now)' "$F" > "$seen"
  checkpoint_outcome() { touch "$T/read"; return 2; }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 60))" "$F" && [ ! -e "$T/read" ] && jq -e 'length == 5000 and .obsolete == null' "$seen" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_outcomes_a_known_outcome_not_due_for_a_recheck_is_passed_by_without_work() {
  T="$(mktemp -d)"; mkdir -p "$T/.cel/checkpoint"; F="$T/.cel/checkpoint/widget.jsonl"
  local now="$EPOCHSECONDS" at t0 ms
  at="$(date -u -d "@$((now - 259200))" +%Y-%m-%dT%H:%M:%SZ)"
  jq -nc --arg at "$at" '
    range(1; 321) as $i
    | ({kind: "call", id: "widget#\($i)@h\($i)", at: $at, repo: "widget", pr: $i, head: "h\($i)", base: "main", call: "land"},
       {kind: "outcome", id: "widget#\($i)@h\($i)", repo: "widget", pr: $i, head: "h\($i)", at: "2026-01-01T00:00:00Z",
        outcome: "land", happened: "landed unchanged", final: false, evidence: [], merged_at: "2026-01-01T00:00:00Z", merged_head: "h\($i)"})' > "$F"
  jq -nc --argjson now "$now" '[range(1; 321) | {key: "widget#\(.)@h\(.)", value: ($now - 60)}] | from_entries' \
    > "$T/.cel/checkpoint/.labels-checked.json"
  _ck_fetch_base() { return 0; }
  checkpoint_outcome() { echo read >> "$T/read.log"; return 1; }
  t0="$(date +%s%N)"
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 60))" "$F" >/dev/null 2>&1
  ms=$(( ( $(date +%s%N) - t0 ) / 1000000 ))
  [ ! -e "$T/read.log" ] || { echo "a not-due outcome was read"; rm -rf "$T"; return 1; }
  [ "$ms" -lt 2000 ] || { echo "passing 320 not-due outcomes took ${ms} ms"; rm -rf "$T"; return 1; }
  assert_eq "$(jq 'length' "$T/.cel/checkpoint/.labels-checked.json")" 320 \
    || { echo "a not-due mark was pruned"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
