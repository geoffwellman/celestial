# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"

# What a tick costs: each step logs `steward step <name> <ms>ms` on stderr,
# and runs exactly as it would unwrapped - its output and status are its own.
test_steward_step_logs_its_time_and_keeps_its_status() {
  local out rc=0
  _cost_probe() { printf 'probe out\n'; return 3; }
  out="$(_steward_step probe _cost_probe 2>&1)" || rc=$?
  assert_eq "$rc" 3 || return 1
  assert_contains "$out" "probe out" || return 1
  printf '%s\n' "$out" | grep -qxE 'steward step probe [0-9]+ms' || { echo "no step line: $out"; return 1; }
}

# The stamp-gated hygiene steps run on the first tick, are skipped inside
# their interval, and run again once it has passed.
test_steward_every_runs_first_then_after_its_interval() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/state" _STEWARD_HYGIENE_SECS=1800 out
  _cost_count() { printf 'x' >> "$T/runs"; }
  out="$(_steward_every hygiene _cost_count 2>&1)"
  assert_eq "$(cat "$T/runs" 2>/dev/null)" "x" || { echo "the first tick did not run it"; rm -rf "$T"; return 1; }
  assert_contains "$out" "steward step hygiene " || { rm -rf "$T"; return 1; }
  out="$(_steward_every hygiene _cost_count 2>&1)"
  assert_eq "$(cat "$T/runs")" "x" || { echo "ran again inside its interval"; rm -rf "$T"; return 1; }
  assert_contains "$out" "steward step hygiene skipped" || { rm -rf "$T"; return 1; }
  # another step's stamp is its own
  _steward_every other _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xx" || { rm -rf "$T"; return 1; }
  # the interval passes
  printf 'hygiene %s\nother %s\n' "$((EPOCHSECONDS - 1801))" "$EPOCHSECONDS" > "$T/state.every"
  _steward_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xxx" || { echo "did not run after its interval"; rm -rf "$T"; return 1; }
  _steward_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xxx" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A stamp that cannot be kept never silences a step.
test_steward_every_runs_when_the_stamp_cannot_be_written() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/missing/dir/state" _STEWARD_HYGIENE_SECS=1800
  : > "$T/missing"   # a file where the directory would be
  _cost_count() { printf 'x' >> "$T/runs"; }
  _steward_every hygiene _cost_count 2>/dev/null
  _steward_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xx" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The mail sweep's one pass per mailbox answers exactly what one
# _steward_unread_actionable per recipient did: cursors and their holes,
# root's console cursor, mail to "all", and only escalations, decisions and
# blockers from someone other than the steward.
test_steward_unread_actionable_all_matches_the_per_recipient_answer() {
  local T; T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"; mkdir -p "$CEL_INBOX_DIR"
  local f="$CEL_INBOX_DIR/alpha.jsonl" who rows n ts want_n want_ts
  {
    printf '%s\n' '{"id":"01","ts":"2020-01-03T00:00:00Z","from":"w","to":"a-orch","kind":"decision","message":"m"}'
    printf '%s\n' '{"id":"02","ts":"2020-01-01T00:00:00Z","from":"w","to":"a-orch","kind":"escalation","message":"m"}'
    printf '%s\n' '{"id":"03","ts":"2020-01-02T00:00:00Z","from":"steward","to":"a-orch","kind":"blocked","message":"m"}'
    printf '%s\n' '{"id":"04","ts":"2020-01-04T00:00:00Z","from":"w","to":"a-orch","kind":"status","message":"m"}'
    printf '%s\n' '{"id":"05","ts":"2020-01-05T00:00:00Z","from":"w","to":"all","kind":"blocked","message":"m"}'
    printf '%s\n' '{"id":"06","ts":"2020-01-06T00:00:00Z","from":"w","to":"root","kind":"decision","message":"m"}'
    printf '%s\n' '{"id":"07","ts":"2020-01-07T00:00:00Z","from":"w","to":"root","kind":"escalation","message":"m"}'
    printf '%s\n' '{"id":"08","kind":"resolution","ref":"06","to":"root"}'
    printf '%s\n' '{"id":"09","from":"w","to":"b-orch","kind":"blocked","message":"no ts"}'
    printf '%s\n' '{"id":"10","ts":"2020-01-10T00:00:00Z","from":"w","to":"c-orch","kind":"decision","message":"m"}'
  } > "$f"
  printf '02\n01' > "$CEL_INBOX_DIR/alpha.a-orch.cursor"          # read to 02, but 01 is a hole
  printf '06' > "$CEL_INBOX_DIR/alpha.root.console.cursor"          # the console read root to 06
  printf '10' > "$CEL_INBOX_DIR/alpha.c-orch.cursor"
  rows="$(_steward_unread_actionable_all alpha "$f" a-orch all b-orch c-orch root)" || { echo "the pass failed"; rm -rf "$T"; return 1; }
  for who in a-orch all b-orch c-orch root; do
    want_n="$(_steward_unread_actionable alpha "$who" | grep -c . || true)"
    want_ts="$(_steward_unread_actionable alpha "$who" | jq -r .ts | sort | sed -n 1p)"
    n="$(printf '%s\n' "$rows" | awk -F'\t' -v w="$who" '$1 == w { print $2 }')"
    ts="$(printf '%s\n' "$rows" | awk -F'\t' -v w="$who" '$1 == w { print $3 }' | tr '\037' '\n' | sort | sed -n 1p)"
    assert_eq "${n:-0}/$ts" "$want_n/$want_ts" || { echo "recipient $who"; rm -rf "$T"; return 1; }
  done
  # the fixture covers what it claims to
  assert_eq "$(printf '%s\n' "$rows" | awk -F'\t' '$1 == "a-orch" { print $2 }')" 2 || { rm -rf "$T"; return 1; }
  assert_eq "$(printf '%s\n' "$rows" | awk -F'\t' '$1 == "b-orch" { print $3 }' | tr '\037' '\n' | grep -cx null)" 1 || { rm -rf "$T"; return 1; }
  # a torn line: unknown, never "nothing"
  printf '{"id":"11","ts":\n' >> "$f"
  if _steward_unread_actionable_all alpha "$f" a-orch >/dev/null 2>&1; then echo "a corrupt mailbox read as an answer"; rm -rf "$T"; return 1; fi
  rm -rf "$T"
}
