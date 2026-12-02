# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"

# What a tick costs - each step's `steward step <name> <ms>ms` line on stderr,
# and a failing step's status ending the tick - is the Rust tick's
# (rust/crates/cel-steward), checked through `cel steward` in
# tests/steward.test.sh: test_steward_tick_logs_each_step_on_stderr and
# test_steward_tick_ends_at_a_failing_step.

# What the tick does with a stamp-gated step (rust/crates/cel-steward,
# Tick::run): asks _steward_every_due, runs the step, and records it with
# _steward_every_done only when it succeeded.
_cost_every() { # <name> <cmd...>
  local name="$1" rc=0; shift
  _steward_every_due "$name" || return 0
  "$@" || rc=$?
  [ "$rc" -ne 0 ] || _steward_every_done "$name"
  return "$rc"
}

# The stamp-gated hygiene steps run on the first tick, are skipped inside
# their interval, and say so, and run again once it has passed.
test_steward_every_runs_first_then_after_its_interval() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/state" _STEWARD_HYGIENE_SECS=1800 out
  _cost_count() { printf 'x' >> "$T/runs"; }
  out="$(_cost_every hygiene _cost_count 2>&1)"
  assert_eq "$(cat "$T/runs" 2>/dev/null)" "x" || { echo "the first tick did not run it"; rm -rf "$T"; return 1; }
  [[ "$out" != *skipped* ]] || { echo "a step that ran said it was skipped: $out"; rm -rf "$T"; return 1; }
  out="$(_cost_every hygiene _cost_count 2>&1)"
  assert_eq "$(cat "$T/runs")" "x" || { echo "ran again inside its interval"; rm -rf "$T"; return 1; }
  assert_eq "$out" "steward step hygiene skipped (runs every 1800s)" || { rm -rf "$T"; return 1; }
  # another step's stamp is its own
  _cost_every other _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xx" || { rm -rf "$T"; return 1; }
  # the interval passes
  printf 'hygiene %s\nother %s\n' "$((EPOCHSECONDS - 1801))" "$EPOCHSECONDS" > "$T/state.every"
  _cost_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xxx" || { echo "did not run after its interval"; rm -rf "$T"; return 1; }
  _cost_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xxx" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A stamp that cannot be kept never silences a step.
test_steward_every_runs_when_the_stamp_cannot_be_written() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/missing/dir/state" _STEWARD_HYGIENE_SECS=1800
  : > "$T/missing"   # a file where the directory would be
  _cost_count() { printf 'x' >> "$T/runs"; }
  _cost_every hygiene _cost_count 2>/dev/null
  _cost_every hygiene _cost_count 2>/dev/null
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

# A stamp dated in the future (a clock that stepped back) never skips a step.
test_steward_every_runs_past_a_future_stamp() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/state" _STEWARD_HYGIENE_SECS=1800
  _cost_count() { printf 'x' >> "$T/runs"; }
  printf 'hygiene %s\n' "$((EPOCHSECONDS + 30 * 86400))" > "$T/state.every"
  _cost_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs" 2>/dev/null)" "x" || { echo "a future stamp skipped the step"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The stamp is written only after the step succeeded: asking whether it is
# due never stamps it, so one that failed (never marked done) runs again on
# the next tick.
test_steward_every_reruns_a_failed_step_next_tick() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/state" _STEWARD_HYGIENE_SECS=1800 rc=0
  _cost_fail() { printf 'x' >> "$T/runs"; return 2; }
  _cost_every hygiene _cost_fail 2>/dev/null || rc=$?
  assert_eq "$rc" 2 || { rm -rf "$T"; return 1; }
  _cost_every hygiene _cost_fail 2>/dev/null || true
  assert_eq "$(cat "$T/runs")" "xx" || { echo "a failed step was stamped"; rm -rf "$T"; return 1; }
  _cost_ok() { printf 'y' >> "$T/runs"; }
  _cost_every hygiene _cost_ok 2>/dev/null
  _cost_every hygiene _cost_ok 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xxy" || { echo "a succeeded step was not stamped"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The ready-ticket sweep lists a repo's remote branches once per sweep - but
# only a listing that succeeded is kept. One that failed is asked again for
# the next ticket, so that ticket still sees the branch someone is on.
test_ready_tickets_failed_ls_remote_is_not_kept() {
  local T; T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" HOME="$T/home"
  local _STEWARD_STATE="$T/state"
  mkdir -p "$T/alpha/repos/widget" "$HOME" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\ntickets: {system: linear}\nproducts: [{name: bundle, repos: [widget], orchestrator: auto}]\nrepos: [{name: widget, prefix: WG, linear_team: WG}]\n' > "$T/alpha/workspace.yaml"
  printf 'LINEAR_API_KEY=fixture\n' > "$T/alpha/env.local"
  : > "$T/sent"
  cmd_inbox() { printf '%s\n' "$3" >> "$T/sent"; }
  curl() { cat >/dev/null; printf '{"data":{"issues":{"nodes":[{"identifier":"WG-1","title":"one"},{"identifier":"WG-2","title":"two"}]}}}'; }
  git() {
    case " $* " in
      *" ls-remote "*)
        local n; n=$(( $(cat "$T/lsr" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/lsr"
        [ "$n" -gt 1 ] || return 128
        printf '0000000000000000000000000000000000000000\trefs/heads/WG-2-someone\n' ;;
      *) command git "$@" ;;
    esac
  }
  _steward_ready_tickets '{"result":{"agents":[]}}' >/dev/null 2>&1
  assert_eq "$(cat "$T/lsr")" 2 || { echo "the failed listing was not asked again"; rm -rf "$T"; return 1; }
  if grep -q 'WG-2 is in' "$T/sent"; then
    echo "WG-2 has a branch but was handed off"; rm -rf "$T"; return 1
  fi
  grep -q 'WG-1 is in' "$T/sent" || { echo "WG-1 has no branch and was not handed off"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
