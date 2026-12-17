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

# A CALL THAT STAYS OPEN IS READ AGAIN WHILE OTHERS FAIL: calls 1-4's reads always fail (a second each), and calls 5-8
# wait to become final. Over four runs of four seconds, every one of 5-8 is read and becomes final: a call whose read
# keeps failing does not hold the others at the head of the backlog.
test_outcomes_calls_waiting_to_become_final_are_read_when_others_always_fail() {
  _ob_ws
  checkpoint_outcome() {
    local n; n="$(jq -r .pr <<<"$2")"
    sleep 1
    [ "$n" -ge 5 ] || return 1
    jq -nc '{outcome: "land", happened: "landed unchanged", final: true, evidence: [], merged_at: "2026-01-01T00:00:00Z", merged_head: null}'
  }
  local r
  for r in 1 2 3 4; do _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 4))" "$F" >/dev/null 2>&1; done
  assert_eq "$(jq -c 'select(.kind == "outcome" and .final == true) | .pr' "$F" | sort -n | paste -sd' ')" "5 6 7 8" \
    || { echo "final outcomes recorded for: $(jq -c 'select(.kind == "outcome" and .final == true) | .pr' "$F" | paste -sd' ')"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A RUN KILLED DURING A READ KEEPS ITS TRY: the call's try is on disk before its read starts, so the next run reads another
# call first - the killed call goes to the back. (Killing the run is what a step that is stopped, or a box that goes down,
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
  : > "$T/read.log"
  checkpoint_outcome() {
    jq -r .pr <<<"$2" >> "$T/read.log"
    jq -nc '{outcome: "land", happened: "landed unchanged", final: false, evidence: [], merged_at: "2026-01-01T00:00:00Z", merged_head: null}'
  }
  _checkpoint_outcomes "$T" "$((EPOCHSECONDS + 30))" "$F" >/dev/null 2>&1
  assert_eq "$(head -n 1 "$T/read.log")" 2 \
    || { echo "the next run read $(head -n 1 "$T/read.log") first: $(paste -sd' ' "$T/read.log")"; rm -rf "$T"; return 1; }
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
