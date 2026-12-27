# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"   # sp_snapshot
source "$CEL_ROOT/tests/lib/ports.sh"
source "$CEL_ROOT/tests/lib/mail-record.sh"
source "$CEL_ROOT/tests/lib/quota-stub.sh"   # the subscription fixture and its provider stub
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)

# THE STEP AS THE TICK RUNS IT. The subscription, usage-pace, root-mail and
# AFK sweeps are native (rust/crates/cel-steward/src/steps/subs.rs and
# mailbox.rs): their tests below run `cel steward --step <name>` against the
# test's fixture box in $T. Bash the step asks through the bridge is the
# test's own where $T/stubs.sh defines it (the bridge's suite seam,
# CEL_BRIDGE_TEST_STUBS). herdr and gh need only be on PATH for these steps:
# one the fixture did not write answers nothing.
_step() { # <name> [NAME=VALUE...]
  local name="$1" b; shift
  mkdir -p "$T/bin"; [ -f "$T/stubs.sh" ] || : > "$T/stubs.sh"
  for b in herdr gh; do
    [ -x "$T/bin/$b" ] || { printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/$b"; chmod +x "$T/bin/$b"; }
  done
  env PATH="$T/bin:$PATH" CEL_BRIDGE_TEST_STUBS="$T/stubs.sh" CEL_STEWARD_STATE="$_STEWARD_STATE" "$@" \
    "$CEL_ROOT/bin/cel" steward --step "$name"
}

# A STORED READING, STAMPED NOW. A tick starts a read of the providers
# (quota_refresh_behind) when the stored reading is missing or due, and that read
# is the providers' own - it would race the answer under test. The steward reads
# no part of the stored reading (cel quota does), and these fixtures answer from
# the subscription files they write, so a reading stamped now stands in and the
# tick starts no read. The one test that wants a read stores none (below).
_steward_reading_fresh() {
  local d="${CEL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cel}"
  export CEL_QUOTA_REFRESH_SECS=86400
  mkdir -p "$d"
  jq -nc --argjson at "$(date +%s)" \
    '{at: $at, doc: {subscriptions: [], balances: [], orch_pool: null, gateway: []}, pool_view: null, failed: null}' \
    > "$d/quota-reading.json"
}

# How many reads are queued behind the refresh lock. A read a tick started while
# another held the lock waits in `flock -w 120`; the first read's own flock has
# exited by then, so a queued one is a second read. Asked of /proc, never waited for.
_steward_reads_queued() { # <cache dir>
  local p n=0
  for p in /proc/[0-9]*; do
    case "$({ tr '\0' ' ' < "$p/cmdline"; } 2>/dev/null)" in "flock -w 120 "*) ;; *) continue ;; esac
    grep -qzxF -- "CEL_CACHE=$1" "$p/environ" 2>/dev/null && n=$((n + 1))
  done
  printf '%s' "$n"
}

# Waits, bounded, until a read holds the refresh lock: the moment a second tick
# could start a second read by mistake. Fails when none takes it.
_steward_wait_lock_held() { # <lock file>
  local i=0
  until [ -e "$1" ] && ! flock -n "$1" true 2>/dev/null; do
    i=$((i + 1)); [ "$i" -lt 300 ] || return 1
    sleep 0.1
  done
}

# A steward launch that is refused says WHY on the tick, as its last line: the
# refusal's reason and its fix (lib/run.sh _run_box_login_refuse). The launch's own
# output is kept back, so the tick shows only that line. Tested through the
# orchestrator launch helper, which every steward launch goes through.
test_steward_launch_says_a_refusals_reason_and_fix_on_the_tick() {
  local d rc=0 out err
  d="$(mktemp -d)"; mkdir -p "$d/bin"
  cat >"$d/bin/cel" <<'SH'
#!/usr/bin/env bash
printf 'cel agent start orchestrator: widget-orch would run claude on the box'\''s own login\n'
printf 'Nothing was stopped, claimed, written or started. Fix: add `via: gateway` to profile x, then run this again.\n'
exit 1
SH
  chmod +x "$d/bin/cel"
  out="$(PATH="$d/bin:$PATH" _steward_launch_orch widget alpha 2>"$d/err")" || rc=$?
  err="$(cat "$d/err")"
  rm -rf "$d"
  assert_eq "$rc" 1 || return 1
  assert_eq "$out" "" || return 1
  assert_eq "$err" 'Nothing was stopped, claimed, written or started. Fix: add `via: gateway` to profile x, then run this again.' || return 1
}

# The dedup window is what separates a reminder from spam: first call for a
# key fires and records, an immediate second call for the same key does not,
# a different key does.
test_steward_due_rate_limits_per_key() {
  local T; T="$(mktemp -d)"
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  _steward_due "repo#1-changes"
  assert_fails _steward_due "repo#1-changes"
  _steward_due "repo#2-changes"
  assert_contains "$(cat "$T/state")" "repo#1-changes"
  rm -rf "$T"
}

# A key recorded inside its window is answered with no process (b281). Whatever the record holds, the answer is the edit's own.
test_steward_due_recorded_answers_as_the_edit_does() {
  local T rec edit fast; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/state"
  for rec in 'k 999990' 'k 999001' 'k 999000' 'k 990000' 'k 1000500' 'k' 'k soon' 'k 12.5' 'k1 999990' '' \
    $'k 990000\nk 999990' $'k 999990\nk 990000' $'k 999990\nother 1'; do
    printf '%s\n' "$rec" > "$T/state"
    edit=due; _steward_state_due k 1000000 1000 < "$T/state" > /dev/null || edit=held
    fast=due; ! _steward_due_recorded k 1000000 1000 || fast=held
    assert_eq "[$rec] $fast" "[$rec] $edit" || { rm -rf "$T"; return 1; }
  done
  rm "$T/state"
  assert_fails _steward_due_recorded k 1000000 1000
  rm -rf "$T"
}

# Runs "<fn> <i>" for i = 1..n in parallel, every writer released at the same
# instant: each reports ready, then blocks on a lock the test holds until all
# n have reported. A barrier, not a sleep, so the overlap is the point of the
# test rather than an accident of timing.
_steward_barrier_run() { # <n> <fn>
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

# Writers on different keys, released together, lose none of each other's
# records - and leave no temp file behind.
test_steward_concurrent_due_on_different_keys_loses_none() {
  local T i missing=0; T="$(mktemp -d)"
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  _due_key() { _steward_due "repo#$1-changes"; }
  _steward_barrier_run 24 _due_key
  for i in $(seq 1 24); do
    grep -q "^repo#$i-changes " "$T/state" || missing=$((missing + 1))
  done
  assert_eq "$missing" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(find "$T" -name 'state.*' ! -name state.lock | wc -l | tr -d ' ')" 0
  rm -rf "$T"
}

# A writer killed between its temp file and the rename leaves the temp behind.
# The next edit sweeps the file's own temps once they are an hour old - the
# current mktemp names and the old fixed `.tmp` / `.tmp.<pid>` ones - and
# never a fresh temp (a writer still mid-edit) or a sibling state or lock file.
test_steward_state_edit_sweeps_stale_temps_only() {
  local T f; T="$(mktemp -d)"
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  for f in state.tmp state.tmp.4242 state.Ab12Cd state.services state.lock state.suite-lock \
           state.decide-stale.lock state.services.Qx81Lm; do
    printf 'x\n' > "$T/$f"; touch -d '2 hours ago' "$T/$f"
  done
  printf 'x\n' > "$T/state.Zz99Yy"   # a temp another writer is still filling
  _steward_due "repo#1-changes"
  local left; left="$(cd "$T" && ls -A | LC_ALL=C sort | paste -sd' ' -)"
  assert_eq "$left" "state state.Zz99Yy state.decide-stale.lock state.lock state.services state.services.Qx81Lm state.suite-lock"
  rm -rf "$T"
}

# The same for every other shared writer: first-noted records (the team
# sweep's), forgets and the service down-counts, interleaved.
test_steward_concurrent_note_forget_and_service_writes_lose_none() {
  local T i bad=0; T="$(mktemp -d)"
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  for i in $(seq 1 24); do printf 'old-%s 100\n' "$i"; done > "$T/state"
  _mixed_write() {
    case $(( $1 % 3 )) in
      0) _steward_state_edit "$_STEWARD_STATE" _steward_state_note "seen-$1" "$(date +%s)" ;;
      1) _steward_forget "old-$1" ;;
      2) _steward_state_edit "$_STEWARD_STATE.services" _steward_state_set "alpha/svc$1" 2 1 ;;
    esac
  }
  _steward_barrier_run 24 _mixed_write
  for i in $(seq 1 24); do
    case $(( i % 3 )) in
      0) grep -q "^seen-$i " "$T/state" || bad=$((bad + 1))
         grep -q "^old-$i " "$T/state" || bad=$((bad + 1)) ;;
      1) ! grep -q "^old-$i " "$T/state" || bad=$((bad + 1)) ;;
      2) grep -q "^alpha/svc$i 2 1$" "$T/state.services" || bad=$((bad + 1))
         grep -q "^old-$i " "$T/state" || bad=$((bad + 1)) ;;
    esac
  done
  assert_eq "$bad" 0
  rm -rf "$T"
}

# A worker's mailbox name and its herdr agent name are the same string by
# construction - that identity is what lets the steward nudge a worker at all,
# so it is asserted rather than assumed. The mailbox is what `cel inbox send`
# files mail under, from <repo>-<branch>; the agent name is the launcher's,
# from <repo>/<branch>; only the separator in the source differs.
test_worker_mailbox_name_is_its_agent_name() {
  source "$CEL_ROOT/lib/run.sh"
  local d; d="$(mktemp -d)"
  CEL_INBOX_DIR="$d" "$CEL_ROOT/bin/cel" inbox send 'widget-WG-1-feature' x --from t --workspace w >/dev/null 2>&1
  # and a hyphenated repo name survives both intact
  CEL_INBOX_DIR="$d" "$CEL_ROOT/bin/cel" inbox send 'long-product-name-ABCD-38-x' x --from t --workspace w >/dev/null 2>&1
  assert_eq "$(jq -r .to "$d/w.jsonl")" "$(_run_agent_name 'widget/WG-1-feature')
$(_run_agent_name 'long-product-name/ABCD-38-x')"
  rm -rf "$d"
}

# --- an orchestrator's workspace ---------------------------------------------
# The orchestrator steps themselves are native (tests/steward-orch.test.sh);
# this box is what the owner-card, clear and decide tests below read.
_orch_fixture() { # [roster-json]
  T="$(mktemp -d)"
  export HOME="$T/home"; mkdir -p "$HOME"
  export CEL_REGISTRY="$T/registry.yaml"
  export CEL_INBOX_DIR="$T/inbox"; mkdir -p "$CEL_INBOX_DIR"
  mkdir -p "$T/alpha/repos/widget" "$T/alpha/products/bundle"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  cat > "$T/alpha/workspace.yaml" <<YAML
name: alpha
tickets: {system: linear, trigger_state: Ready}
products:
  - {name: bundle, repos: [widget], orchestrator: auto}
  - {name: lone, repos: [gadget], orchestrator: manual}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG, linear_team: ALPHA}
  - {name: gadget, url: "git@github.com:someone/gadget.git", prefix: OT, linear_team: ALPHA}
YAML
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  : > "$T/launched"
  # The launch is one function precisely so a test can replace it: running
  # `cel agent start` for real would start a pane on the live box.
  _steward_launch_orch() { printf '%s %s\n' "$1" "$2" >> "$T/launched"; return "${STUB_LAUNCH_RC:-0}"; }
  ROSTER='{"result":{"agents":[{"name":"core","agent_status":"idle","pane_id":"w:p1"}]}}'
  LIVE_ROSTER='{"result":{"agents":[{"name":"bundle-orch","agent_status":"idle","pane_id":"w:p2"}]}}'
}

# An open owner card, written the way `cel decide ask` records one.
_owner_card() { # <ws> <id> <title> <blocks>
  jq -nc --arg id "$2" --arg t "$3" --arg b "$4" \
    '{id: $id, ts: "2026-11-01T00:00:00+00:00", to: "owner", from: "root", kind: "decision", title: $t, message: $t, blocks: $b, asker: "root", options: [], context: "fixture"}' \
    >> "$CEL_INBOX_DIR/$1.jsonl"
}
_steward_rows() { jq -c 'select(.from == "steward")' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null | wc -l | tr -d ' '; }

# Names are matched literally: a product name is never a pattern.
test_steward_owner_card_matches_names_literally() {
  _orch_fixture
  _owner_card alpha 1700000000000000001 "xzy orchestrator is down" "xzy-orch taking turns"
  assert_eq "$(_steward_owner_card alpha x.y-orch x.y)" ""
  _owner_card alpha 1700000000000000002 "x.y orchestrator is down" ""
  assert_eq "$(_steward_owner_card alpha x.y-orch x.y)" "1700000000000000002	x.y orchestrator is down"
  rm -rf "$T"
}

_stale_launch_fixture() {
  _orch_fixture
  export CEL_UPDATE_DIR="$T/update"
  run_stale_orchestrators() {
    printf 'bundle-orch\talpha\tmodel differs\tcel agent start orchestrator --product bundle --workspace alpha --restart\n'
    [ -z "${SECOND_STALE_AGENT:-}" ] || printf 'lone-orch\talpha\tmissing inbox hook\tcel agent start orchestrator --product lone --workspace alpha --restart\n'
    return 0
  }
}

# CLEARED ONCE PER CHANGE. A mailbox from before roll-up holds several open
# launch items under the one key. Taking down one per tick said `cleared:`
# every tick while the card stayed open; every one goes in one pass, under one
# line. A difference that comes back after that is news, and clearing it again
# is one more line.
_legacy_stale_item() { # <id>
  printf '{"id":"%s","ts":"2026-10-01T00:00:00+00:00","to":"root","from":"steward","kind":"status","message":"steward: after the update to 0000000, bundle-orch runs an older launch line (model differs)","fp":"orch-stale"}\n' \
    "$1" >> "$CEL_INBOX_DIR/alpha.jsonl"
}
_stale_cleared_count() {
  jq -s '[.[] | select(.from == "steward" and .kind == "status"
          and (.message | startswith("cleared: stale launch differences in alpha")))] | length' \
    "$CEL_INBOX_DIR/alpha.jsonl"
}

# Every steward clear works the same way: an open item under the key, one
# word; every duplicate goes with it, and nothing is said once nothing is open.
test_steward_clear_takes_every_open_item_down_with_one_line() {
  _stale_launch_fixture
  _legacy_stale_item 1690000000000000001
  _legacy_stale_item 1690000000000000002
  local j
  for j in 1 2 3; do _steward_clear alpha orch-stale "stale launch differences in alpha are gone"; done
  assert_eq "$(_stale_cleared_count)" 1
  assert_eq "$(cmd_inbox open --fp orch-stale --from steward --for root --workspace alpha | tail -n1)" ""
  rm -rf "$T"
}

# A resolve that fails leaves the item open: saying `cleared:` would be false.
test_steward_clear_says_nothing_when_the_item_could_not_be_resolved() {
  _stale_launch_fixture
  _legacy_stale_item 1690000000000000001
  local real; real="$(declare -f cmd_inbox)"
  eval "${real/cmd_inbox/_real_cmd_inbox}"
  cmd_inbox() { [ "$1" != resolve ] || return 1; _real_cmd_inbox "$@"; }
  _steward_clear alpha orch-stale "stale launch differences in alpha are gone"
  eval "$real"
  assert_eq "$(_stale_cleared_count)" 0
  assert_eq "$(cmd_inbox open --fp orch-stale --from steward --for root --workspace alpha | tail -n1)" 1690000000000000001
  rm -rf "$T"
}

# --- the subscriptions the fleet actually runs on ----------------------------
# A Claude or Codex window at 100% stops every worker on that account. The
# sweep speaks ONCE per account per tick, rolled up like every other steward
# condition.
_sub_fixture() { # <five-hour-pct>
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  printf '%s\n' "$1" > "$T/pct"
  cat > "$T/stubs.sh" <<EOF
_subscription_accounts() { printf 'claude\ta1b2c3\tfixture-token\n'; }
subscription_usage() {
  jq -nc --argjson p "\$(cat "$T/pct")" \\
    '{provider: "claude", account: "a1b2c3",
      windows: [{name: "5h", used_pct: \$p, resets_at: "2099-09-18T09:00:00Z"}],
      extra: {state: "enabled", reason: ""}}'
}
EOF
  _steward_reading_fresh
}

test_steward_warns_once_about_a_subscription_window_over_the_threshold() {
  _sub_fixture 85
  # Three ticks, the real dedup window: the steward says it ONCE. A window
  # that sits at 85% for a morning is one fact, not one fact every five
  # minutes, and the mailbox is what an operator actually reads.
  local i
  for i in 1 2 3; do _step subscriptions >/dev/null 2>&1; done
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'subscription a1b2c3')" "1"
  assert_contains "$mail" "claude"
  assert_contains "$mail" "85%"
  rm -rf "$T"
}

test_steward_blocks_on_a_subscription_window_at_a_hundred() {
  _sub_fixture 100
  _step subscriptions >/dev/null 2>&1
  # A spent window is a BLOCKER, not a note: it is the reason the next
  # delegation refuses, and it stays open until someone or something clears it.
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_contains "$open" "blocked"
  assert_contains "$open" "claude"
  assert_contains "$open" "resets"
  rm -rf "$T"
}

test_steward_clears_a_subscription_blocker_when_the_window_drops() {
  _sub_fixture 100
  _step subscriptions >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "claude"
  printf '40\n' > "$T/pct"
  _step subscriptions >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared:"
  rm -rf "$T"
}

# A POOL whose every usable account is spent or cooling is a blocker of its
# own (`pool-<name>`), naming when it comes back, and it comes down the tick an
# account in it is free. The pool is read as `cel quota` reads it: the vault,
# gateway.pools, the cached rows and the gateway's cooling (the last two the
# test's own). Pools are applied (`cel gateway pools --apply` wrote
# pools-applied.json) unless the fixture is told `unapplied`.
_pool_steward_fixture() { # [unapplied]
  source "$CEL_ROOT/lib/quota.sh"
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  export CEL_GATEWAY_STATE="$T/gw" CEL_CONFIG_FILE="$T/config.yaml"
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR" "$CEL_GATEWAY_STATE/auth"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  local n
  for n in one two three; do
    jq -nc --arg n "$n" '{type: "claude", account_uuid: ("uuid-" + $n), account: {email_address: ($n + "@example.com")}}' \
      > "$CEL_GATEWAY_STATE/auth/claude-c0ffee11-$n@example.com.json"
  done
  ONE="$(printf uuid-one | sha256sum | cut -c1-6)"; TWO="$(printf uuid-two | sha256sum | cut -c1-6)"
  THREE="$(printf uuid-three | sha256sum | cut -c1-6)"
  printf 'gateway:\n  pools:\n    work: { accounts: [%s, %s] }\n    personal: { accounts: [%s] }\n  default_pool: work\n' \
    "$ONE" "$TWO" "$THREE" > "$CEL_CONFIG_FILE"
  POOL_R1="$(date -u -d "@$(( $(date +%s) + 3 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  POOL_R2="$(date -u -d "@$(( $(date +%s) + 4 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  printf '{}' > "$T/states.json"
  [ "${1:-}" = unapplied ] || printf '{}' > "$CEL_GATEWAY_STATE/pools-applied.json"
  cat > "$T/stubs.sh" <<EOF
_subscription_accounts() { :; }
subscription_list() { cat "$T/subs.json"; }
_cpa_gateway_states() { cat "$T/states.json"; }
EOF
  _steward_reading_fresh
}
_pool_steward_reading() { # <one 5h pct> <two 5h pct>; three has room
  jq -nc --argjson a "$1" --argjson b "$2" --arg r1 "$POOL_R1" --arg r2 "$POOL_R2" '
    def row($n; $u; $r): {provider: "claude", account: ("uuid-" + $n), label: ($n + "@example.com"), source: "cliproxy",
      windows: [{name: "5h", scope: null, used_pct: $u, resets_at: $r}], extra: {state: "enabled", reason: ""}};
    [row("one"; $a; $r1), row("two"; $b; $r2), row("three"; 20; $r1)]' > "$T/subs.json"
}

test_steward_blocks_a_pool_whose_every_account_is_spent() {
  _pool_steward_fixture
  _pool_steward_reading 100 100
  local i f="$CEL_INBOX_DIR/alpha.jsonl"
  for i in 1 2 3; do _step subscriptions >/dev/null 2>&1; done
  # one item, a blocker, naming both accounts and the first reset
  assert_eq "$(jq -s '[.[] | select(.fp == "pool-work")] | length' "$f")" 1
  assert_eq "$(jq -r 'select(.fp == "pool-work") | .kind' "$f")" blocked
  assert_eq "$(jq -r 'select(.fp == "pool-work") | .message' "$f")" \
    "steward: pool work is full - every usable account in it is spent or cooling ($ONE 5h 100%, $TWO 5h 100%). Agents on it are refused until it resets at $(sub_reset_human "$POOL_R1")."
  # the pool with room says nothing
  assert_eq "$(jq -s '[.[] | select(.fp == "pool-personal")] | length' "$f")" 0
  # an account comes back: the steward takes its own item down
  _pool_steward_reading 40 100
  _step subscriptions >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --fp pool-work --from steward --for root --workspace alpha | tail -n1)" ""
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared: pool work has an account free again - agents on it are served"
  # the gateway cooling that account fills the pool again, back when it is
  jq -nc --arg r "$(date -u -d "@$(( $(date +%s) + 3600 ))" +%Y-%m-%dT%H:%M:%SZ)" \
    '{"claude-c0ffee11-one@example.com.json": {status: "error", message: "", unavailable: true, next_retry_after: $r},
      "claude-c0ffee11-two@example.com.json": {status: "active", message: "", unavailable: false, next_retry_after: null}}' > "$T/states.json"
  _step subscriptions CEL_STEWARD_WINDOW=0 >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "pool work is full - every usable account in it is spent or cooling ($ONE cooling, $TWO 5h 100%). Agents on it are refused until it resets at $(sub_reset_human "$(jq -r '.[].next_retry_after | strings' "$T/states.json")")."
  unset CEL_GATEWAY_STATE CEL_CONFIG_FILE
  rm -rf "$T"
}

# Configured is not applied: until `cel gateway pools --apply`, the gateway
# serves every account to every agent, so no pool refuses anyone and a full
# pool is no blocker (each spent account is already said on its own).
test_steward_raises_no_pool_item_while_pools_are_not_applied() {
  _pool_steward_fixture unapplied
  _pool_steward_reading 100 100
  _step subscriptions >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  assert_eq "$( [ -f "$f" ] && jq -s '[.[] | select((.fp // "") | startswith("pool-"))] | length' "$f" || echo 0)" 0
  # applied, the same reading is a blocker
  printf '{}' > "$CEL_GATEWAY_STATE/pools-applied.json"
  _step subscriptions >/dev/null 2>&1
  assert_eq "$(jq -s '[.[] | select(.fp == "pool-work")] | length' "$f")" 1
  unset CEL_GATEWAY_STATE CEL_CONFIG_FILE
  rm -rf "$T"
}

# THE STEWARD STARTS ONE READ WHERE NONE IS STORED, AND NO SECOND WHILE IT RUNS.
# A box where only the steward runs has no stored reading, so its subscriptions
# step asks quota_refresh_behind, and one `cel quota --refresh-if-due` starts
# behind the tick's answer. The fixture's HOME holds the credentials and the stub
# stands for both providers, so that read reaches only the stub, and the reading
# it publishes carries the stub's windows. A second tick, made while the first read
# still holds the lock, starts a read that waits behind it: none is queued. Once the
# first has finished, one read's requests went out.
test_steward_tick_with_no_stored_reading_starts_one_read_and_none_while_it_runs() {
  _quota_setup
  _quota_stub_server "$(_claude_body 16)" "$(_codex_body 9 62)" "$(_claude_body 30 45)"
  printf '3000\n' > "$T/delay"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  # the steward's own account reads are none here: the only provider reads are the
  # refresh's, and those go through the stub. The manifest names no balance.
  printf '_subscription_accounts() { :; }\n' > "$T/stubs.sh"
  printf 'providers: {}\n' > "$T/manifest.yaml"
  export CEL_MANIFEST="$T/manifest.yaml"
  local lock="$CEL_CACHE/quota-refresh.lock" reading="$CEL_CACHE/quota-reading.json" i=0
  _step subscriptions >/dev/null 2>&1
  _steward_wait_lock_held "$lock" || { echo "the first tick started no read"; return 1; }
  _step subscriptions >/dev/null 2>&1
  # the negative's own wait: a second read started by the second tick has this long to queue
  sleep 2
  if flock -n "$lock" true 2>/dev/null; then echo "the first read had finished before the second tick"; return 1; fi
  assert_eq "$(_steward_reads_queued "$CEL_CACHE")" 0 || return 1
  while [ "$i" -lt 300 ] && [ ! -s "$reading" ]; do i=$((i + 1)); sleep 0.1; done
  # two Claude logins with their own windows, and the Codex one: three accounts, each read once
  assert_eq "$(jq -c '[.doc.subscriptions[].windows[].used_pct | . + 0] | sort' "$reading")" '[9,16,30,41,45,62]' || return 1
  assert_eq "$(wc -l < "$T/hits" | tr -d ' ')" 3
  _quota_stub_stop
  _quota_teardown
}

# ── services ─────────────────────────────────────────────────────────────────
# A declared service with a `health:` path is probed every tick. ONE tick down
# is a restart, a deploy, a laptop lid; TWO consecutive ticks is a service
# that is not coming back on its own, and that is what root hears about -
# once, rolled up, not every tick forever.
_svc_steward_fixture() { # [restart-policy]
  T="$(mktemp -d)"
  mkdir -p "$T/alpha/.cel" "$T/bin"
  export CEL_REGISTRY="$T/registry.yaml"
  export CEL_INBOX_DIR="$T/inbox"
  export CEL_STEWARD_STATE="$T/steward-state"
  _STEWARD_STATE="$T/steward-state"
  export CEL_SERVICES_HERDR="$T/bin/herdr"
  # The sweep also walks the box's own services.d, so that is a fixture here
  # too: otherwise the suite would probe - and restart - whatever this box
  # really declares.
  export CEL_SERVICES_D="$T/services.d"
  export CEL_SERVICES_STATE="$T/services-state"
  export PATH="$T/bin:$PATH"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  # declared down first, then started on that port: a reserved one
  port_reserve SVC_PORT || return 1
  printf 'name: alpha\nservices:\n  - {name: builder, url: "http://127.0.0.1:%s", health: "/", cmd: "python3 -m http.server %s", cwd: "%s/alpha"%s}\n' \
    "$SVC_PORT" "$SVC_PORT" "$T" "${1:+, restart: $1}" > "$T/alpha/workspace.yaml"
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/calls"
case "\$1 \$2" in
  'pane split') printf '{"result":{"pane_id":"w1:p9"}}' ;;
  # A workspace service is split from its workspace's own agent pane; with
  # no live agent it must refuse, never fall back to the box home.
  'agent list') [ -f "$T/no-agent" ] && printf '{"result":{"agents":[]}}' \
    || printf '{"result":{"agents":[{"cwd":"$T/alpha","pane_id":"w1:p1"}]}}' ;;
  # Box services go to the dedicated \`cel services\` workspace.
  'workspace list') printf '{"result":{"workspaces":[]}}' ;;
  'workspace create') printf '{"result":{"root_pane":{"pane_id":"w1:p1"}}}' ;;
  'pane read')  printf 'EADDRINUSE 4322\n' ;;
  *) printf '{}' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  : > "$T/calls"
}

# The services step is native (rust/crates/cel-steward/src/steps/servers.rs),
# run as `cel steward --step services`; gh must be on PATH for a tick.
_svc_tick() {
  [ -x "$T/bin/gh" ] || { printf '#!/usr/bin/env bash\necho "[]"\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"; }
  "$CEL_ROOT/bin/cel" steward --step services >/dev/null 2>&1
}

test_steward_raises_one_blocker_after_two_down_ticks_and_clears_it() {
  _svc_steward_fixture
  _svc_tick
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  _svc_tick
  local open; open="$(cmd_inbox open --for root --workspace alpha --json)"
  assert_contains "$open" "builder"
  assert_eq "$(printf '%s\n' "$open" | wc -l | tr -d ' ')" 1
  # a third down tick rolls up onto the same item rather than posting a second
  _svc_tick
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | wc -l | tr -d ' ')" 1
  # back up: the item is resolved, because an item nobody takes down is how a
  # mailbox fills with conditions that stopped being true days ago
  ( cd "$T/alpha" && exec python3 -m http.server "$SVC_PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
  SVC_PID=$!
  local i; for i in $(seq 1 20); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$SVC_PORT/" && break; sleep 0.3; done
  _svc_tick
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  kill "$SVC_PID" 2>/dev/null
  rm -rf "$T"
}

# `restart: auto` means the steward tries the obvious thing once before it
# wakes anyone, and SAYS it tried - a blocker that hides an action taken on
# the operator's behalf is worse than no automation.
test_steward_restarts_an_auto_service_once_before_raising() {
  _svc_steward_fixture auto
  _svc_tick
  _svc_tick
  assert_contains "$(cmd_inbox open --for root --workspace alpha --json)" "restarted"
  assert_eq "$(grep -c 'pane split' "$T/calls")" 1
  # and not again on the next tick: one restart per condition, not per tick
  _svc_tick
  assert_eq "$(grep -c 'pane split' "$T/calls")" 1
  rm -rf "$T"
}

# With no live agent in its workspace, an auto restart refuses and names the
# workspace - it never lands in the box services home instead.
test_steward_restart_without_a_workspace_agent_refuses_naming_it() {
  _svc_steward_fixture auto
  touch "$T/no-agent"
  local out rc=0
  out="$(svc_start "$T/alpha" builder 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "started without a workspace pane"; rm -rf "$T"; return 1; }
  assert_contains "$out" "$T/alpha"
  [ -z "$(grep -E '^(pane split|workspace create)' "$T/calls" 2>/dev/null || true)" ] \
    || { echo "fell back to the box services home"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- a mailbox with no reader must not swallow an escalation -----------------
# Nothing is obliged to read root's mailbox: core may not be running. So
# when root mail sits unread with no live reader, the steward
# escalates the FACT - once per workspace, rolled up, self-clearing - as a
# `blocked` item, which is the kind that already raises a desktop notification.
_root_unread_fixture() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR" "$T/bin" "$T/proc"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  export CEL_PROC_DIR="$T/proc"
  cat > "$T/bin/herdr" <<'EOS'
#!/usr/bin/env bash
[ -n "${STUB_AGENTS:-}" ] || STUB_AGENTS='"'"'{"result":{"agents":[]}}'"'"'
printf '%s\n' "$STUB_AGENTS"
EOS
  chmod +x "$T/bin/herdr"
  PATH="$T/bin:$PATH"
  export STUB_AGENTS='{"result":{"agents":[]}}'
  # two hours old, which is past CEL_ROOT_UNREAD_SECS
  local old; old="$(date -Is -d '2 hours ago')"
  printf '%s\n' \
    "$(jq -nc --arg ts "$old" '{id:"100", ts:$ts, to:"root", from:"widget-orch", kind:"escalation", message:"the reviewer pane has been dead for two days"}')" \
    "$(jq -nc --arg ts "$old" '{id:"101", ts:$ts, to:"root", from:"widget-orch", kind:"status", message:"ABC-9 gate green"}')" \
    > "$CEL_INBOX_DIR/alpha.jsonl"
}

test_steward_raises_one_blocker_for_root_mail_nobody_is_reading() {
  _root_unread_fixture
  local i
  for i in 1 2 3; do _step root_unread CEL_STEWARD_WINDOW=0 >/dev/null 2>&1; done
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_eq "$(printf '%s\n' "$open" | wc -l)" "1"
  assert_contains "$open" "nobody is reading"
  assert_contains "$open" "widget-orch"
  assert_contains "$open" "blocked"
  rm -rf "$T"
}

test_steward_says_nothing_about_root_mail_when_a_reader_is_alive() {
  _root_unread_fixture
  export STUB_AGENTS='{"result":{"agents":[{"name":"core"}]}}'
  _step root_unread CEL_STEWARD_WINDOW=0 >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  rm -rf "$T"
}

test_steward_clears_the_root_mail_blocker_once_the_mail_is_read() {
  _root_unread_fixture
  _step root_unread CEL_STEWARD_WINDOW=0 >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "nobody is reading"
  printf '999' > "$CEL_INBOX_DIR/alpha.root.cursor"
  _step root_unread CEL_STEWARD_WINDOW=0 >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared:"
  rm -rf "$T"
}
# A root mailbox that does not parse is not one whose mail was read: the open
# blocker stays, nothing is cleared, and the steward says why in its log.
test_steward_neither_clears_nor_raises_root_mail_it_cannot_parse() {
  _root_unread_fixture
  _step root_unread CEL_STEWARD_WINDOW=0 >/dev/null 2>&1
  local before; before="$(cksum < "$CEL_INBOX_DIR/alpha.jsonl")"
  { printf 'not json\n'; cat "$CEL_INBOX_DIR/alpha.jsonl"; } > "$T/torn"; cat "$T/torn" > "$CEL_INBOX_DIR/alpha.jsonl"
  local out; out="$(_step root_unread CEL_STEWARD_WINDOW=0 2>&1)"
  assert_contains "$out" "alpha: root's mailbox $CEL_INBOX_DIR/alpha.jsonl is corrupt - its unread mail is unknown"
  ! grep -q 'cleared:' "$CEL_INBOX_DIR/alpha.jsonl" || { echo "the steward cleared root mail it could not read"; rm -rf "$T"; return 1; }
  tail -n +2 "$CEL_INBOX_DIR/alpha.jsonl" > "$T/good"; cat "$T/good" > "$CEL_INBOX_DIR/alpha.jsonl"
  assert_eq "$(cksum < "$CEL_INBOX_DIR/alpha.jsonl")" "$before"
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "nobody is reading"
  rm -rf "$T"
}

# --- the AFK sweep -----------------------------------------------------------
# The steward notices when the AFK mode authorising it has run out, and raises
# into EVERY registered workspace's mailbox: an expired AFK is a property of
# the box, not of one product. The fixture registry keeps the test off the
# real box's registrations.
_afk_sweep_fixture() { # <until>
  T="$(mktemp -d)"
  export CEL_AFK_STATE="$T/afk" CEL_INBOX_DIR="$T/inbox"
  export CEL_REGISTRY="$T/registry.yaml"
  mkdir -p "$T/alpha" "$T/beta" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  assert_eq "$(registry_names | sort | paste -sd, -)" "alpha,beta" || return 1
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  source "$CEL_ROOT/lib/afk.sh"
  cmd_afk on --until "$1" --reason 'asleep' >/dev/null
}
_afk_sweep_teardown() { rm -rf "$T"; unset CEL_AFK_STATE CEL_REGISTRY CEL_INBOX_DIR; }
_afk_raised() { # <ws> -> what the steward raised there under the afk key, one message a line
  jq -r 'select(.from == "steward" and .fp == "afk-expired") | .message' "$CEL_INBOX_DIR/$1.jsonl" 2>/dev/null || true
}

test_steward_raises_an_expired_afk_still_on() {
  _afk_sweep_fixture '2020-01-01T00:00:00Z' || return 1
  _step afk_sweep >/dev/null 2>&1
  # One raise per registered mailbox, under the condition key that rolls a
  # repeat up onto the item already open rather than posting a fresh one.
  assert_eq "$(_afk_raised alpha | wc -l | tr -d ' ')" 1 || { _afk_sweep_teardown; return 1; }
  assert_eq "$(_afk_raised beta | wc -l | tr -d ' ')" 1 || { _afk_sweep_teardown; return 1; }
  assert_contains "$(_afk_raised alpha)" "cel afk off"
  assert_contains "$(_afk_raised beta)" "2020-01-01T00:00:00Z"
  _afk_sweep_teardown
}

test_steward_says_nothing_about_a_live_afk() {
  _afk_sweep_fixture '+8h' || return 1
  _step afk_sweep >/dev/null 2>&1
  assert_eq "$(cat "$CEL_INBOX_DIR"/*.jsonl 2>/dev/null)" ""
  _afk_sweep_teardown
}

# AND IT DOES NOT DEPEND ON THIS BOX. With an EMPTY registry the sweep still
# says it out loud in the steward's own output; there is simply no mailbox to
# put it in.
test_steward_afk_sweep_still_speaks_with_an_empty_registry() {
  _afk_sweep_fixture '2020-01-01T00:00:00Z' || return 1
  printf 'workspaces: {}\n' > "$CEL_REGISTRY"
  local out; out="$(_step afk_sweep 2>/dev/null)"
  assert_contains "$out" "AFK expired at 2020-01-01T00:00:00Z"
  assert_eq "$(cat "$CEL_INBOX_DIR"/*.jsonl 2>/dev/null)" ""
  _afk_sweep_teardown
}

# --- the steward never types into an orchestrator pane -----------------------
_nudge_herdr_stub() { # records every herdr argv to $T/herdr.argv
  mkdir -p "$T/bin"; : > "$T/herdr.argv"
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/herdr.argv"
case "\$1 \$2" in "agent get") [ "\$3" = bundle-orch ] && exit 0 || exit 1 ;; esac
exit 0
SH
  chmod +x "$T/bin/herdr"
}


# An expired AFK is one item counting its raises, resolved once AFK is off.
test_cel96_afk_expired_is_one_item_counting_raises_and_resolves_when_cleared() {
  _afk_sweep_fixture '2020-01-01T00:00:00Z' || return 1
  local i; for i in 1 2 3; do _step afk_sweep >/dev/null 2>&1; done
  local f="$CEL_INBOX_DIR/alpha.jsonl" id
  # one item, two updates on it: a count of three on one unresolved condition
  assert_eq "$(jq -s '[.[] | select(.fp == "afk-expired" and .kind == "status")] | length' "$f")" "1"
  id="$(cmd_inbox open --fp afk-expired --from steward --for root --workspace alpha | tail -n1)"
  assert_eq "$(jq -s --arg i "$id" '1 + ([.[] | select(.kind == "update" and .ref == $i)] | length)' "$f")" "3"
  cmd_afk off >/dev/null 2>&1
  _step afk_sweep >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --fp afk-expired --from steward --for root --workspace alpha | tail -n1)" ""
  assert_eq "$(cmd_inbox open --fp afk-expired --from steward --for root --workspace beta | tail -n1)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "resolution" and .ref == $i)] | length' "$f")" "1"
  _afk_sweep_teardown
}

# --- "still needed" is remembered for a week unless it changes --------------
_cel128_sweep_msgs() { # <f> -> count of stale nudges to bundle-orch
  jq -c 'select(.from == "steward" and .to == "bundle-orch")' "$1" | grep -c . || true
}
test_cel128_confirm_takes_several_ids_and_refuses_strangers() {
  _orch_fixture
  source "$CEL_ROOT/lib/decide.sh"
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"a","asker":"bundle-orch","options":[]}' \
    '{"id":"1000000002","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"b","asker":"bundle-orch","options":[]}' >> "$f"
  CEL_INBOX_ME=bundle-orch cmd_decide confirm 1000000001 1000000002 >/dev/null 2>&1
  assert_eq "$(jq -c 'select(.kind == "confirm")' "$f" | grep -c .)" "2"
  assert_fails eval "( CEL_INBOX_ME=some-worker cmd_decide confirm 1000000001 >/dev/null 2>&1 )"
  rm -rf "$T"
}

# --- an account on pace to hit its cap before it resets ---------------------
# The usage card draws the projection; the steward says it ONCE, to root, while
# there is still time to move work off the account, and takes it down when the
# pace no longer gets there. The read is the cached subscription list - no
# provider call per tick.
_pace_fixture() { # <used-pct> <seconds-to-reset>
  source "$CEL_ROOT/lib/quota.sh"
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  _pace_set "$1" "$2"
  subscription_list() { cat "$T/subs.json"; }
  printf 'subscription_list() { cat "%s/subs.json"; }\n' "$T" > "$T/stubs.sh"
}
_pace_set() { # <used-pct> <seconds-to-reset>
  jq -nc --argjson u "$1" --arg r "$(date -u -d "@$(( $(date +%s) + $2 ))" +%Y-%m-%dT%H:%M:%SZ)" \
    '[{provider: "claude", account: "ant-ana", label: "ana@alpha.test", source: "omp",
       windows: [{name: "7d", scope: null, used_pct: $u, resets_at: $r},
                 {name: "5h", scope: null, used_pct: 3, resets_at: $r}]},
      {provider: "claude", account: "ant-ben", label: "ben@alpha.test", source: "omp",
       windows: [{name: "7d", scope: null, used_pct: 10, resets_at: $r}]}]' > "$T/subs.json"
}

test_quota_at_risk_projects_to_the_reset_and_flags_ninety_five() {
  _pace_fixture 80 86400
  # 80% with a day of seven left projects to ~93%: not at risk
  assert_eq "$(subscription_list | quota_at_risk | jq 'length')" "0"
  # 80% with two days left: 5/7 gone -> 112% before reset
  _pace_set 80 172800
  assert_eq "$(subscription_list | quota_at_risk | jq -r '.[0].who')" "ana@alpha.test"
  assert_eq "$(subscription_list | quota_at_risk | jq '.[0].projected_pct >= 100')" "true"
  # 96% now is at risk whatever the pace
  _pace_set 96 600
  assert_eq "$(subscription_list | quota_at_risk | jq 'length')" "1"
  rm -rf "$T"
}

test_steward_warns_once_about_an_account_on_pace_for_its_cap() {
  _pace_fixture 80 172800
  local i; for i in 1 2 3; do _step usage_pace CEL_STEWARD_WINDOW=0 >/dev/null 2>&1; done
  # a warning, not a blocker: one status item, the repeats roll up onto it
  local f="$CEL_INBOX_DIR/alpha.jsonl" id
  assert_eq "$(jq -s '[.[] | select(.fp == "usage-pace")] | length' "$f")" "1"
  id="$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)"
  [ -n "$id" ] || { echo "no open usage-pace item"; return 1; }
  assert_contains "$(jq -r 'select(.fp == "usage-pace") | .message' "$f")" "ana@alpha.test"
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i)] | length' "$f")" "2"
  # off pace again: the steward takes its own item down
  _pace_set 20 172800
  _step usage_pace >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "resolution" and .ref == $i)] | length' "$f")" "1"
  rm -rf "$T"
}

test_steward_says_nothing_about_usage_with_headroom() {
  _pace_fixture 20 172800
  _step usage_pace >/dev/null 2>&1
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" ""
  rm -rf "$T"
}

# A RESET IN THE PAST IS NOT A FORECAST. The read is the cached list, and
# nothing refreshes a cache file between `cel quota` runs, so a reading can
# outlive its reset. Once the reset passes, that reading describes a window
# that is over: it is not at risk, the open item comes down, and the past
# reset is never quoted.
test_quota_at_risk_ignores_a_window_whose_reset_has_passed() {
  _pace_fixture 97 -3600
  assert_eq "$(subscription_list | quota_at_risk | jq 'length')" "0"
  rm -rf "$T"
}

test_steward_clears_the_pace_item_once_the_reset_passes_and_never_cites_it() {
  _pace_fixture 97 600
  _step usage_pace CEL_STEWARD_WINDOW=0 >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl" id past i
  id="$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)"
  [ -n "$id" ] || { echo "no open usage-pace item"; return 1; }
  # the reset goes by; the cached reading still says 97%
  _pace_set 97 -3600
  past="$(jq -r '.[0].windows[0].resets_at' "$T/subs.json")"
  for i in 1 2 3; do _step usage_pace CEL_STEWARD_WINDOW=0 >/dev/null 2>&1; done
  assert_eq "$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i)] | length' "$f")" "0"
  if grep -qF "$past" "$f"; then echo "cited a reset already past: $past"; return 1; fi
  rm -rf "$T"
}

# AH-261116: the same thing the way it reached the box. The reading is in the
# real cache (no stub for the list), its reset in Anthropic's own spelling
# (`...T02:09:59.995970+00:00`), and the clock really passes that reset - the
# steward remembers what it quoted, so the test cannot fake the time by
# rewriting the reading. Then the account's own read fails (down, or
# rate-limited). Both steward items come down ONCE and stay down, the cached
# list says "reset, no fresh reading", and only a fresh reading of the new
# window over the line raises again - at once, because the four-hour repeat
# window spoke for the window that is over.
_reset_fixture() {
  source "$CEL_ROOT/lib/quota.sh"
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward CEL_CACHE="$T/cache"
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR" "$CEL_CACHE"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  export CEL_SUB_ANTHROPIC_URL="http://127.0.0.1:1/api/oauth/usage"
  _subscription_accounts() { printf 'claude\tpi\tfixture-token\n'; }
  declare -f _subscription_accounts > "$T/stubs.sh"
  _steward_reading_fresh
}
_reset_reading() { # <window> <used-pct> <seconds-to-reset>: pi's reading, taken just now
  RESET_AT=$(( $(date +%s) + $3 ))
  jq -nc --arg w "$1" --argjson u "$2" --arg r "$(date -u -d "@$RESET_AT" +%Y-%m-%dT%H:%M:%S.995970+00:00)" \
    '{provider: "claude", account: "pi", label: "ana@alpha.test", source: "direct",
      windows: [{name: $w, scope: null, used_pct: $u, resets_at: $r}],
      extra: {state: "enabled", reason: ""}}' > "$(_sub_cache_file claude pi)"
}
# The clock passes the reading's reset. By then the reading is ten minutes
# old, so the account's next read is a fresh one - which fails here.
_reset_passes() {
  while [ "$(date +%s)" -le "$RESET_AT" ]; do sleep 0.2; done
  touch -d "@$(( $(date +%s) - 600 ))" "$(_sub_cache_file claude pi)"
}

_reset_pace_case() { # <window>
  _reset_fixture
  local f="$CEL_INBOX_DIR/alpha.jsonl" id past i
  _reset_reading "$1" 97 5
  _step usage_pace >/dev/null 2>&1
  id="$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)"
  [ -n "$id" ] || { echo "97% of $1 raised no usage-pace item"; return 1; }
  # the reset passes and nothing re-reads the account - the incident: the
  # gateway's reading sat in the cache four hours past its reset
  _reset_passes
  past="$(jq -r '.windows[0].resets_at' "$(_sub_cache_file claude pi)")"
  for i in 1 2 3; do _step usage_pace CEL_STEWARD_WINDOW=0 >/dev/null 2>&1; done
  assert_eq "$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i)] | length' "$f")" "0"
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "resolution" and .ref == $i)] | length' "$f")" "1"
  # the raise quoted it while it was ahead; nothing said since does
  assert_eq "$(jq -s --arg i "$id" --arg p "$past" '[.[] | select(.id != $i) | (.message // "") | select(contains($p))] | length' "$f")" "0"
  assert_eq "$(_sub_line "$(subscription_list --cached | jq -c '.[0]')")" "$1 reset, no fresh reading   "
  # then the account's own read fails: still down, still said once
  for i in 1 2 3; do
    _step subscriptions CEL_STEWARD_WINDOW=0 >/dev/null 2>&1
    _step usage_pace CEL_STEWARD_WINDOW=0 >/dev/null 2>&1
  done
  assert_eq "$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)" ""
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("cleared:"))] | length' "$f")" "1"
  assert_eq "$(_sub_line "$(subscription_list --cached | jq -c '.[0]')")" "$1 reset, no fresh reading   "
  assert_eq "$(subscription_list --cached | jq -r '.[0].extra | .state + " | " + .failed.why')" "enabled | no connection (curl exit 7)"
  # the new window, read fresh and over the line: raised again, at once
  _reset_reading "$1" 97 600
  _step usage_pace >/dev/null 2>&1
  [ -n "$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)" ] || {
    echo "a fresh post-reset reading at 97% of $1 raised nothing"; return 1; }
  rm -rf "$T"
}
test_steward_clears_a_5h_pace_item_after_its_reset_until_a_fresh_reading() { _reset_pace_case 5h; }
test_steward_clears_a_7d_pace_item_after_its_reset_until_a_fresh_reading() { _reset_pace_case 7d; }

_reset_sub_case() { # <window>
  _reset_fixture
  local f="$CEL_INBOX_DIR/alpha.jsonl" id i
  _reset_reading "$1" 97 5
  _step subscriptions >/dev/null 2>&1
  id="$(cmd_inbox open --fp sub-claude-pi --from steward --for root --workspace alpha | tail -n1)"
  [ -n "$id" ] || { echo "97% of $1 raised no subscription item"; return 1; }
  _reset_passes
  for i in 1 2 3; do _step subscriptions CEL_STEWARD_WINDOW=0 >/dev/null 2>&1; done
  assert_eq "$(cmd_inbox open --fp sub-claude-pi --from steward --for root --workspace alpha | tail -n1)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i)] | length' "$f")" "0"
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("cleared:"))] | length' "$f")" "1"
  assert_contains "$(jq -r 'select((.message // "") | startswith("cleared:")) | .message' "$f")" "$1 reset, no fresh reading"
  assert_eq "$(_sub_line "$(subscription_list --cached | jq -c '.[0]')")" "$1 reset, no fresh reading   "
  assert_eq "$(subscription_list --cached | jq -r '.[0].extra | .state + " | " + .failed.why')" "enabled | no connection (curl exit 7)"
  _reset_reading "$1" 97 600
  _step subscriptions >/dev/null 2>&1
  [ -n "$(cmd_inbox open --fp sub-claude-pi --from steward --for root --workspace alpha | tail -n1)" ] || {
    echo "a fresh post-reset reading at 97% of $1 raised nothing"; return 1; }
  rm -rf "$T"
}
test_steward_clears_a_5h_subscription_item_after_its_reset_until_a_fresh_reading() { _reset_sub_case 5h; }
test_steward_clears_a_7d_subscription_item_after_its_reset_until_a_fresh_reading() { _reset_sub_case 7d; }

# A WEEK SPENT TO 100% IS NOT TAKEN DOWN BY ITS 5H WINDOW RESETTING: the reset
# window has no number and says nothing, and the week speaks for the account.
_spent_week_reading() { # [age-seconds]: pi's reading - 5h reset an hour ago, 7d spent until tomorrow
  local f; f="$(_sub_cache_file claude pi)"
  jq -nc --arg p "$(date -u -d "@$(( $(date +%s) - 3600 ))" +%Y-%m-%dT%H:%M:%S.995970+00:00)" \
         --arg n "$(date -u -d "@$(( $(date +%s) + 86400 ))" +%Y-%m-%dT%H:%M:%S.995970+00:00)" \
    '{provider: "claude", account: "pi", label: "ana@alpha.test", source: "direct",
      windows: [{name: "5h", scope: null, used_pct: 97, resets_at: $p},
                {name: "7d", scope: null, used_pct: 100, resets_at: $n}],
      extra: {state: "enabled", reason: ""}}' > "$f"
  touch -d "@$(( $(date +%s) - ${1:-0} ))" "$f"
}

test_steward_raises_a_spent_week_beside_a_reset_five_hour_window() {
  _reset_fixture
  _spent_week_reading
  _step subscriptions >/dev/null 2>&1
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_contains "$open" "blocked"
  assert_contains "$open" "spent its 7d window (100%)"
  _step usage_pace >/dev/null 2>&1
  assert_contains "$(jq -r 'select(.fp == "usage-pace") | .message' "$CEL_INBOX_DIR/alpha.jsonl")" "claude 7d: 100% now"
  rm -rf "$T"
}

# AND A READ THAT FAILS DOES NOT MAKE IT LOOK FINE. The week keeps its last
# number, said to be the last known reading: the item stays open, its repeats
# say so, and nothing clears it until a reading does.
test_steward_keeps_alerting_on_a_spent_week_a_failed_read_cannot_refresh() {
  _reset_fixture
  local f="$CEL_INBOX_DIR/alpha.jsonl" id i
  _spent_week_reading
  _step subscriptions >/dev/null 2>&1
  id="$(cmd_inbox open --fp sub-claude-pi --from steward --for root --workspace alpha | tail -n1)"
  [ -n "$id" ] || { echo "a spent week raised no item"; return 1; }
  # ten minutes on, the account's read fails
  touch -d "@$(( $(date +%s) - 600 ))" "$(_sub_cache_file claude pi)"
  for i in 1 2 3; do _step subscriptions CEL_STEWARD_WINDOW=0 >/dev/null 2>&1; done
  assert_eq "$(cmd_inbox open --fp sub-claude-pi --from steward --for root --workspace alpha | tail -n1)" "$id"
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("cleared:"))] | length' "$f")" "0"
  assert_contains "$(jq -s -r --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i) | .message] | last // ""' "$f")" \
    "spent its 7d window (100%, last known reading"
  assert_contains "$(_sub_line "$(subscription_list --cached | jq -c '.[0]')")" "7d 100% (last known, read "
  _step usage_pace >/dev/null 2>&1
  assert_contains "$(jq -r 'select(.fp == "usage-pace") | .message' "$f")" "claude 7d: 100% at the last known reading (read "
  rm -rf "$T"
}

# BUT HOURS UNREAD IS NOT A PACE (AH-261118). An account whose gateway refresh
# was refused sat in the pace item as "73% at the last known reading, ~X% at
# reset" for fifteen hours. Past CEL_SUB_UNREAD_AFTER_H it is said as not read
# since then, why and what to do - never forecast - and the item stays open on
# that alone until a reading comes back.
test_steward_says_an_account_unread_for_hours_instead_of_forecasting_it() {
  _pace_fixture 10 172800
  local f="$CEL_INBOX_DIR/alpha.jsonl" old r msg
  old="$(date -u -d "@$(( $(date +%s) - 15 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  r="$(date -u -d "@$(( $(date +%s) + 172800 ))" +%Y-%m-%dT%H:%M:%SZ)"
  jq --arg o "$old" --arg r "$r" '.[0] |= (.windows = [{name: "7d", scope: null, used_pct: 73, resets_at: $r, stale: true, read_at: $o}]
      | .extra = {state: "needs_login", reason: "needs login: cel gateway login claude - the gateway cannot refresh it (invalid grant)"})' \
    "$T/subs.json" > "$T/s.json" && mv "$T/s.json" "$T/subs.json"
  _step usage_pace >/dev/null 2>&1
  msg="$(jq -r 'select(.fp == "usage-pace") | .message' "$f")"
  assert_contains "$msg" "ana@alpha.test (claude) not read since $old: needs login: cel gateway login claude - the gateway cannot refresh it (invalid grant) (last known 7d 73% not forecast)"
  if printf '%s' "$msg" | grep -q 'at reset'; then echo "forecast an unread account: $msg"; return 1; fi
  [ -n "$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)" ] || { echo "no open usage-pace item"; return 1; }
  # a fresh reading under the line takes it down
  _pace_set 10 172800
  _step usage_pace >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --fp usage-pace --from steward --for root --workspace alpha | tail -n1)" ""
  rm -rf "$T"
}

# AND A SPENT ONE STAYS SPENT: unread at 100% is still on the pace item, said
# as spent as of its last reading - never projected, never merely "not
# forecast".
test_steward_says_an_unread_spent_week_is_spent_as_of_its_last_reading() {
  _pace_fixture 10 172800
  local f="$CEL_INBOX_DIR/alpha.jsonl" old r msg
  old="$(date -u -d "@$(( $(date +%s) - 15 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  r="$(date -u -d "@$(( $(date +%s) + 172800 ))" +%Y-%m-%dT%H:%M:%SZ)"
  jq --arg o "$old" --arg r "$r" '.[0] |= (.windows = [{name: "7d", scope: null, used_pct: 100, resets_at: $r, stale: true, read_at: $o}]
      | .extra = {state: "needs_login", reason: "needs login: cel gateway login claude"})' \
    "$T/subs.json" > "$T/s.json" && mv "$T/s.json" "$T/subs.json"
  _step usage_pace >/dev/null 2>&1
  msg="$(jq -r 'select(.fp == "usage-pace") | .message' "$f")"
  assert_contains "$msg" "ana@alpha.test (claude 7d: 100% spent (last known, not read since $old))"
  # said ONCE for the account - the not-read line names the week as spent and
  # leaves the when to the line above
  assert_contains "$msg" "ana@alpha.test (claude) not read since $old: needs login: cel gateway login claude (last known 7d 100% spent)"
  assert_eq "$(printf '%s' "$msg" | grep -o '100% spent (last known' | wc -l)" 1
  if printf '%s' "$msg" | grep -q 'at reset\|not forecast\|null'; then echo "forecast, hedged or null in a spent week: $msg"; return 1; fi
  rm -rf "$T"
}

# ---- the tick, as `cel steward` runs it -------------------------------------
# bin/cel hands the tick to the Rust runtime (rust/crates/cel-steward), which
# runs the steps through one bridge shell with lib/steward.sh sourced. A tick
# here runs exactly that, against a fixture box in the caller's $T: stub herdr
# (each call logged to $T/herdr.calls), gh, omp, tailscale, systemd, node and
# rex, a curl that reaches nothing but the box web servers (dash, pages) -
# they already answer, so the tick starts none - and a git that cannot fetch
# and whose origin lists one release tag, this build's own, so the daily
# update check finds nothing newer. (A remote it cannot list at all ends the
# tick at update_check: that step's `latest="$(ls-remote | ...)"` fails under
# errexit and pipefail, as it did in the bash tick under bin/cel.)
_stk_fixture() {
  local real_git stub; real_git="$(command -v git)"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
  export CEL_STEWARD_STATE="$T/state" CEL_STEWARD_LOCK="$T/tick.lock"
  export CEL_PROC="$T/proc" CEL_PROC_DIR="$T/proc" CEL_PROC_ROOT="$T/proc" CEL_SERVE_PROC_ROOT="$T/proc"
  export CEL_SERVE_PROC_DATA='' CEL_SERVE_ADOPT_DATA='[]' CEL_SERVE_STATE="$T/serve"
  export CEL_SERVE_SYSTEMCTL="$T/bin/systemctl" CEL_SYSTEMD_DIR="$T/systemd" CEL_SERVICES_D="$T/services.d"
  export CEL_WORKTREE_ROOT="$T/wt" CEL_SUITE_LOCK="$T/suite.lock" CEL_UPDATE_DIR="$T/update"
  export CEL_CONFIG_FILE="$T/config.yaml" CEL_MANIFEST="$T/agents.yaml" CEL_CACHE="$T/cache"
  export CEL_STEWARD_HERDR="$T/bin/herdr" CEL_SERVICES_HERDR="$T/bin/herdr"
  export CEL_PAGES_PORT=7780 CEL_PAGES_PUBLIC_PORT=7781 CEL_PAGES_HOST=127.0.0.1
  mkdir -p "$HOME" "$T/bin" "$T/proc" "$T/inbox" "$T/cache" "$T/alpha/.cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget, prefix: WG}]\nproducts:\n  - {name: bundle, repos: [widget]}\n' \
    > "$T/alpha/workspace.yaml"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\ncase "$1 $2" in "agent list") echo %s ;; *) echo "{}" ;; esac\n' \
    "$T/herdr.calls" "'{\"result\":{\"agents\":[]}}'" > "$T/bin/herdr"
  printf '#!/usr/bin/env bash\necho "[]"\n' > "$T/bin/gh"
  for stub in omp tailscale systemctl systemd-run node rex; do
    printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/$stub"
  done
  # the dashboard (dash's default port: the fixture config sets none) and
  # both pages tiers answer; nothing else does
  printf '#!/usr/bin/env bash\nfor a; do case "$a" in %s|%s|%s) exit 0 ;; esac; done\nexit 1\n' \
    "http://127.0.0.1:7770/api/session" "http://127.0.0.1:$CEL_PAGES_PORT/" "http://127.0.0.1:$CEL_PAGES_PUBLIC_PORT/" \
    > "$T/bin/curl"
  printf '#!/usr/bin/env bash\ncase " $* " in\n  *" fetch "*) exit 1 ;;\n  *" ls-remote "*) printf "%%s\\trefs/tags/v%%s\\n" 0000000000000000000000000000000000000000 %q; exit 0 ;;\nesac\nexec %q "$@"\n' \
    "$(tr -d '[:space:]' < "$CEL_ROOT/VERSION")" "$real_git" > "$T/bin/git"
  chmod +x "$T/bin/"*
  export PATH="$T/bin:$PATH"
  _steward_reading_fresh
}

# Every step of the tick, in the tick's order (yaml_warm first, the fleet
# cache warm-up last), less gc and box, which --no-gc skips.
_STK_STEPS="yaml_warm rex_generation rex_sweep_notice rex_upgrade rex_agents_down lane_duplicates agent_list dead_agents held_prs_load review_sweep solo_sweep sample team_sweep clear_dead_panes root_unread afk_sweep blocked_agents mail_sweep loops stores decide_return page_feedback checkpoint_labels pipeline_runs images qa_record update_check update_hold ready_tickets ci_runners quota subscriptions orch_pool usage_pace memory mem_restart orphans services suite_lock servers gateway_catalog gateway_callers tailnet_binds orphan_servers orchestrators inbox_hooks old_watchers sessions_note_roster stale_orchestrators serve_sweep preview_sweep unledgered_report build_daemons fleet_cache_warm"

# The names on a tick's `steward step <name> ...` lines, in order, one line.
_stk_steps() { # <stderr file>
  awk '/^steward step / { printf "%s%s", (n++ ? " " : ""), $3 }' "$1"
}

# Ticks never overlap. A tick that finds one running exits at once, with 0,
# before it touches herdr, gc or anything else; a step asked for by hand
# (`--step`) that finds one exits 75 (EX_TEMPFAIL) - it did nothing.
test_steward_tick_exits_when_another_holds_the_lock() {
  local T; T="$(mktemp -d)"
  _stk_fixture
  bash -c 'exec -a "cel steward" sleep 3' &
  local holder=$!
  printf '%s\n' "$holder" > "$CEL_STEWARD_LOCK"
  sleep 0.3
  local out rc=0; out="$("$CEL_ROOT/bin/cel" steward --no-gc 2>&1)" || rc=$?
  assert_eq "$rc" "0" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "a tick is already running (pid $holder) - this one exits" || { rm -rf "$T"; return 1; }
  [ ! -e "$T/herdr.calls" ] || { echo "a locked-out tick still ran herdr"; rm -rf "$T"; return 1; }
  if printf '%s' "$out" | grep -q 'steward tick\|steward step'; then echo "a locked-out tick started: $out"; rm -rf "$T"; return 1; fi
  assert_eq "$(cat "$CEL_STEWARD_LOCK")" "$holder" || { rm -rf "$T"; return 1; }
  rc=0; out="$("$CEL_ROOT/bin/cel" steward --no-gc --step memory 2>&1)" || rc=$?
  assert_eq "$rc" "75" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "a tick is already running (pid $holder) - this one exits" || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$CEL_STEWARD_LOCK")" "$holder" || { rm -rf "$T"; return 1; }
  wait "$holder"
  # and a dead holder's claim is stale, not a wedge: the next tick runs, and
  # gives its own claim back when it ends
  rc=0; out="$("$CEL_ROOT/bin/cel" steward --no-gc 2>&1)" || rc=$?
  assert_eq "$rc" "0" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "tick complete" || { echo "stale claim blocked a tick"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$CEL_STEWARD_LOCK")" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The pidfile is read and written under the flock; a tick that cannot take
# the flock (within 5s) has not synchronised with whoever holds it, so it must
# not claim - whatever the pidfile says - and goes.
test_regression_steward_tick_does_not_claim_without_the_flock() {
  local T holder i rc=0; T="$(mktemp -d)"
  _stk_fixture
  : > "$CEL_STEWARD_LOCK"
  ( exec 9>>"$CEL_STEWARD_LOCK"; flock 9; exec sleep 30 ) &
  holder=$!
  for i in $(seq 1 50); do flock -n "$CEL_STEWARD_LOCK" -c true 2>/dev/null || break; sleep 0.1; done
  local out; out="$("$CEL_ROOT/bin/cel" steward --no-gc 2>&1)" || rc=$?
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  assert_eq "$rc" "0" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "could not take the tick lock $CEL_STEWARD_LOCK within 5s - this one exits" || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$CEL_STEWARD_LOCK")" "" || { echo "claimed a tick without the flock: $out"; rm -rf "$T"; return 1; }
  [ ! -e "$T/herdr.calls" ] || { echo "a tick without the flock still ran herdr"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# GC ON ITS OWN TIMER: while cel-steward-gc.timer is installed and active a
# tick passes gc by, and says so; with none - or one installed but stopped -
# the tick runs gc itself, as it always did, so gc never runs less often than
# before. gc's own run (`--step gc --wait`, what that timer runs) is never
# passed by.
test_steward_tick_leaves_gc_to_its_own_timer_and_runs_it_without_one() {
  local T rc=0; T="$(mktemp -d)"
  _stk_fixture
  # the box sweep is not due: gc's gate is all that differs between the ticks
  printf 'box-sweep %s\n' "$EPOCHSECONDS" > "$CEL_STEWARD_STATE"
  "$CEL_ROOT/bin/cel" steward > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  grep -qE '^steward step gc [0-9]+ms$' "$T/err" || { echo "no gc timer, and the tick did not run gc:"; cat "$T/err"; rm -rf "$T"; return 1; }
  mkdir -p "$CEL_SYSTEMD_DIR"; printf '[Timer]\nOnActiveSec=3min\n' > "$CEL_SYSTEMD_DIR/cel-steward-gc.timer"
  printf '#!/usr/bin/env bash\n[ "$*" = "--user is-active --quiet cel-steward-gc.timer" ]\n' > "$T/bin/systemctl"
  rc=0; "$CEL_ROOT/bin/cel" steward > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "tick complete" || { rm -rf "$T"; return 1; }
  grep -qx 'steward step gc skipped (cel-steward-gc.timer runs it)' "$T/err" || { echo "no skip line:"; cat "$T/err"; rm -rf "$T"; return 1; }
  if grep -qE '^steward step gc [0-9]+ms' "$T/err"; then echo "the tick ran gc beside its own timer"; cat "$T/err"; rm -rf "$T"; return 1; fi
  grep -qE '^steward step box [0-9]+ms$' "$T/err" || { echo "the box step went with gc"; cat "$T/err"; rm -rf "$T"; return 1; }
  # the timer's own run is the step itself, ungated
  rc=0; "$CEL_ROOT/bin/cel" steward --step gc --wait > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  grep -qE '^steward step gc [0-9]+ms$' "$T/err" || { echo "gc's own run did not run gc:"; cat "$T/err"; rm -rf "$T"; return 1; }
  # installed but stopped: gc is back in the tick
  printf '#!/usr/bin/env bash\nexit 3\n' > "$T/bin/systemctl"
  rc=0; "$CEL_ROOT/bin/cel" steward > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  grep -qE '^steward step gc [0-9]+ms$' "$T/err" || { echo "a stopped gc timer, and the tick did not run gc:"; cat "$T/err"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE LABELS' OWN TIMER: while cel-steward-labels.timer is installed and active
# a tick passes the risk checkpoint's labels by, and says so; with none - or one
# installed but stopped - the tick runs them itself. The timer's own run
# (`--step checkpoint_labels --wait`) runs them, and is never passed by.
test_steward_tick_passes_labels_timer_step_by_while_its_timer_runs_it() {
  local T rc=0; T="$(mktemp -d)"
  _stk_fixture
  "$CEL_ROOT/bin/cel" steward > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  grep -qE '^steward step checkpoint_labels [0-9]+ms$' "$T/err" || { echo "no labels timer, and the tick did not run the labels:"; cat "$T/err"; rm -rf "$T"; return 1; }
  mkdir -p "$CEL_SYSTEMD_DIR"; printf '[Timer]\nOnActiveSec=5min\n' > "$CEL_SYSTEMD_DIR/cel-steward-labels.timer"
  printf '#!/usr/bin/env bash\n[ "$*" = "--user is-active --quiet cel-steward-labels.timer" ]\n' > "$T/bin/systemctl"
  rm -f "$T/state.every"  # due again: the first tick stamped the step
  rc=0; "$CEL_ROOT/bin/cel" steward > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "tick complete" || { rm -rf "$T"; return 1; }
  grep -qx 'steward step checkpoint_labels skipped (cel-steward-labels.timer runs it)' "$T/err" || { echo "no skip line:"; cat "$T/err"; rm -rf "$T"; return 1; }
  if grep -qE '^steward step checkpoint_labels [0-9]+ms' "$T/err"; then echo "the tick ran the labels beside their own timer"; cat "$T/err"; rm -rf "$T"; return 1; fi
  rc=0; "$CEL_ROOT/bin/cel" steward --step checkpoint_labels --wait > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  grep -qE '^steward step checkpoint_labels [0-9]+ms$' "$T/err" || { echo "the timer's own run did not run the labels:"; cat "$T/err"; rm -rf "$T"; return 1; }
  printf '#!/usr/bin/env bash\nexit 3\n' > "$T/bin/systemctl"
  rc=0; "$CEL_ROOT/bin/cel" steward > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  grep -qE '^steward step checkpoint_labels [0-9]+ms$' "$T/err" || { echo "a stopped labels timer, and the tick did not run the labels:"; cat "$T/err"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ...AND NEVER AT THE SAME MOMENT AS A TICK: gc's own run holds the tick's
# claim. A tick that finds it running waits for it, says so once, and then
# runs every step - it is not skipped. A gc run that outlasts the wait
# (CEL_STEWARD_CLAIM_WAIT) ends the tick before it touches anything, as a
# tick that finds another tick does.
test_steward_tick_waits_for_gc_on_its_own_timer_then_runs_every_step() {
  local T rc=0 gc t0 out; T="$(mktemp -d)"
  _stk_fixture
  bash -c 'exec -a "cel steward --step gc --wait" sleep 2' &
  gc=$!
  until grep -qa -- '--step gc' "/proc/$gc/cmdline" 2>/dev/null; do sleep 0.05; done
  printf '%s\n' "$gc" > "$CEL_STEWARD_LOCK"
  t0="$(date +%s%N)"
  "$CEL_ROOT/bin/cel" steward --no-gc > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "steward: \`cel steward --step gc\` is already running (pid $gc) - this one waits for it, up to 300s" \
    || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'waits for it' "$T/out")" 1 || { rm -rf "$T"; return 1; }
  [ $(( ($(date +%s%N) - t0) / 1000000 )) -ge 1500 ] || { echo "the tick did not wait for gc"; rm -rf "$T"; return 1; }
  # the wait comes first: the tick begins only once gc has given the claim back
  [ "$(grep -n 'waits for it' "$T/out" | cut -d: -f1)" -lt "$(grep -n 'steward tick ' "$T/out" | cut -d: -f1)" ] \
    || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "tick complete" || { rm -rf "$T"; return 1; }
  assert_eq "$(_stk_steps "$T/err")" "$_STK_STEPS" || { cat "$T/err"; rm -rf "$T"; return 1; }
  wait "$gc"
  bash -c 'exec -a "cel steward --step gc --wait" sleep 30' &
  gc=$!
  until grep -qa -- '--step gc' "/proc/$gc/cmdline" 2>/dev/null; do sleep 0.05; done
  printf '%s\n' "$gc" > "$CEL_STEWARD_LOCK"; rm -f "$T/herdr.calls"
  rc=0; out="$(CEL_STEWARD_CLAIM_WAIT=1 "$CEL_ROOT/bin/cel" steward --no-gc 2>&1)" || rc=$?
  kill "$gc"; wait "$gc" 2>/dev/null || true
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "steward: \`cel steward --step gc\` is still running (pid $gc) after 1s - this one exits" || { rm -rf "$T"; return 1; }
  if printf '%s' "$out" | grep -q 'steward tick\|steward step'; then echo "a tick ran beside gc: $out"; rm -rf "$T"; return 1; fi
  [ ! -e "$T/herdr.calls" ] || { echo "a tick that never had the claim ran herdr"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# WHAT A TICK COSTS, STEP BY STEP: every step that runs logs `steward step
# <name> <ms>ms` on stderr (the journal under the timer), in the tick's order;
# --no-gc runs neither gc nor box. On the next tick a stamp-gated step inside
# its interval says it was skipped, and a once-a-window step says nothing.
test_steward_tick_logs_each_step_on_stderr() {
  local T rc=0; T="$(mktemp -d)"
  _stk_fixture
  "$CEL_ROOT/bin/cel" steward --no-gc > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" "0" || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "tick complete" || { rm -rf "$T"; return 1; }
  assert_eq "$(_stk_steps "$T/err")" "$_STK_STEPS" || { cat "$T/err"; rm -rf "$T"; return 1; }
  if grep '^steward step ' "$T/err" | grep -vqE '^steward step [a-z_]+ [0-9]+ms$'; then
    echo "a step line is not '<name> <ms>ms':"; grep '^steward step ' "$T/err" | grep -vE '^steward step [a-z_]+ [0-9]+ms$'
    rm -rf "$T"; return 1
  fi
  # the second tick, inside every interval
  rc=0; "$CEL_ROOT/bin/cel" steward --no-gc > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" "0" || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  assert_eq "$(_stk_steps "$T/err")" "$(printf '%s\n' $_STK_STEPS | grep -vxE 'rex_upgrade|update_check' | paste -sd' ')" \
    || { cat "$T/err"; rm -rf "$T"; return 1; }
  local s
  for s in checkpoint_labels:3600 ready_tickets:900 ci_runners:600 qa_record:600 stale_orchestrators:1800 preview_sweep:1800 unledgered_report:1800; do
    grep -qxF "steward step ${s%%:*} skipped (runs every ${s#*:}s)" "$T/err" \
      || { echo "no skipped line for ${s%%:*}:"; cat "$T/err"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# A FAILING STEP ENDS THE TICK, as it did under bin/cel's `set -e`: its line
# says it failed and with what, no later step runs, and the tick exits with
# that status. A reap window that is not a number of hours makes the gc step
# refuse. (Under memory pressure the tick overrides the window with 2h and gc
# would really run, so the case cannot be set up there.)
test_steward_tick_ends_at_a_failing_step() {
  local avail; avail="$(awk '/MemAvailable/ { print $2 }' /proc/meminfo)"
  [ "${avail:-0}" -ge 4194304 ] || { echo "note: stepped aside: under 4 GiB available, the tick would override the reap window and run gc"; return 0; }
  local T rc=0 n; T="$(mktemp -d)"
  _stk_fixture
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/docker"; chmod +x "$T/bin/docker"
  CEL_STEWARD_REAP_HOURS=bad "$CEL_ROOT/bin/cel" steward > "$T/out" 2> "$T/err" || rc=$?
  assert_contains "$(cat "$T/out")" "cel gc: --reap requires a positive whole number of hours" || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  n="$(sed -nE 's/^steward step gc [0-9]+ms failed \(exit ([0-9]+)\)$/\1/p' "$T/err")"
  [ -n "$n" ] || { echo "no failed gc step line:"; cat "$T/err"; rm -rf "$T"; return 1; }
  assert_eq "$n" "1" || { rm -rf "$T"; return 1; }
  assert_eq "$rc" "$n" || { rm -rf "$T"; return 1; }
  assert_eq "$(_stk_steps "$T/err")" "yaml_warm rex_generation rex_sweep_notice rex_upgrade rex_agents_down lane_duplicates gc" \
    || { cat "$T/err"; rm -rf "$T"; return 1; }
  if grep -q 'tick complete' "$T/out"; then echo "the tick went on past its failing step"; rm -rf "$T"; return 1; fi
  rm -rf "$T"
}

# BUT A BAD SHARE RECORD OR A SERVICES STATE THAT CANNOT BE WRITTEN IS NOT A
# FAILING STEP (b50): each is said once, every later step runs and the tick
# completes; the next tick, the causes unchanged, says neither again.
test_steward_tick_goes_on_past_a_bad_share_record_and_unwritable_service_counts() {
  local T rc=0 port; T="$(mktemp -d)"
  _stk_fixture
  export CEL_PAGES_PUBLIC_ROOT="$T/pub" CEL_STEWARD_SVC_STATE="$T/svc-counts" CEL_SERVICES_STATE="$T/services-state"
  mkdir -p "$T/pub/bad" "$T/services.d" "$CEL_STEWARD_SVC_STATE"
  printf '{"expires":' > "$T/pub/bad/.share.json"
  port_reserve port || { rm -rf "$T"; return 1; }   # nothing may answer on it
  printf '{"name":"broker","port":%s,"cmd":"x","cwd":"%s","health":"/"}\n' "$port" "$T" > "$T/services.d/broker.json"
  local share="public share record $T/pub/bad/.share.json cannot be read"
  local counts="could not record the services' down counts in $CEL_STEWARD_SVC_STATE"
  "$CEL_ROOT/bin/cel" steward --no-gc > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" "0" || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "tick complete" || { rm -rf "$T"; return 1; }
  assert_eq "$(_stk_steps "$T/err")" "$_STK_STEPS" || { cat "$T/err"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -cF -- "$share" "$T/out")" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -cF -- "$counts" "$T/out")" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  rc=0; "$CEL_ROOT/bin/cel" steward --no-gc > "$T/out" 2> "$T/err" || rc=$?
  assert_eq "$rc" "0" || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "tick complete" || { rm -rf "$T"; return 1; }
  if grep -qF -e "$share" -e "$counts" "$T/out"; then echo "said again:"; cat "$T/out"; rm -rf "$T"; return 1; fi
  rm -rf "$T"
}

# --- steps side by side, against every step in turn --------------------------
# A step declared to share nothing with the one before it runs beside it
# (rust/crates/cel-steward/src/uses.rs): the blocked agents beside the AFK
# sweep. From copies of the same box, a tick that way and the same tick with
# every step in turn (CEL_STEWARD_SERIAL=1) end with the same status, say the
# same - the tick's clock, the steps' times and the box's free memory aside -
# and leave every mailbox and state file byte for byte the same
# (sp_snapshot). The box is _stk_fixture's, its data, state and cache homes
# inside it (the runtime linked there, as sp_setup does), with herdr naming
# the roster in $T/roster.json and the panes in $T/panes, the dead-agent
# check's clock in $T/now and the box's memory a fixture.
_par_box() {
  R="$(mktemp -d)"; T="$R/box"; mkdir -p "$T"
  _stk_fixture
  export XDG_DATA_HOME="$T/data" XDG_STATE_HOME="$T/state-home" XDG_CACHE_HOME="$T/cache-home"
  rt_fixture_install || return 1
  export CEL_STEWARD_STATE="$T/steward/state" CEL_AFK_STATE="$T/afk" CEL_FLEET_CACHE_SECS=0
  export CEL_MEMINFO="$T/meminfo" CEL_BRIDGE_TEST_STUBS="$T/stubs.sh" TZ=UTC
  mkdir -p "$T/steward"
  printf 'MemTotal: 16777216 kB\nMemAvailable: 12582912 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' > "$T/meminfo"
  printf '_rex_now() { cat "%s/now"; }\n' "$T" > "$T/stubs.sh"
  printf '2000000000\n' > "$T/now"
  : > "$T/panes"
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "agent list") cat "$T/roster.json" ;;
  "workspace list") awk '{ print \$1 }' "$T/panes" | sort -u | jq -Rn '{result: {workspaces: [inputs | {workspace_id: .}]}}' ;;
  "pane list") awk -v w="\$4" '\$1 == w { print \$2 }' "$T/panes" | jq -Rn '{result: {panes: [inputs | {pane_id: .}]}}' ;;
  *) echo '{}' ;;
esac
SH
  _par_roster
}
_par_roster() { # <name:status:workspace:pane>...: the agents herdr names, each in an open pane
  local e n s w p a=""
  : > "$T/panes"
  for e in "$@"; do
    IFS=: read -r n s w p <<<"$e"
    a+="${a:+,}{\"name\":\"$n\",\"agent_status\":\"$s\",\"pane_id\":\"$w:$p\",\"cwd\":\"$T/alpha\"}"
    printf '%s %s:%s\n' "$w" "$w" "$p" >> "$T/panes"
  done
  printf '{"result":{"agents":[%s]}}\n' "$a" > "$T/roster.json"
}
_par_save() { tar -C "$R" -cf "$R/box.tar" box; }
_par_restore() { rm -rf "$T" && tar -C "$R" -xf "$R/box.tar"; }
# One tick from the saved box: serial (every step in turn) or side (side by
# side); <prep> runs on the restored box first.
_par_run() { # <out dir> <serial|side> [prep]
  local o="$1" rc=0 t0 serial=""
  [ "$2" = serial ] && serial=1
  _par_restore; [ -z "${3:-}" ] || "$3"
  mkdir -p "$o"; t0="$(date +%s%N)"
  env -u CEL_STEWARD_SERIAL ${serial:+CEL_STEWARD_SERIAL=1} "$CEL_ROOT/bin/cel" steward --no-gc >"$o/out.raw" 2>"$o/err.raw" || rc=$?
  printf '%s\n' "$(( ($(date +%s%N) - t0) / 1000000 ))" > "$o/wall"
  printf '%s\n' "$rc" > "$o/rc"
  sed -E 's/steward tick [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}/steward tick <clock>/; s/memory pressure: [0-9]+MB available/memory pressure: <n>MB available/' \
    "$o/out.raw" > "$o/out"
  sed -E 's/^(steward step [a-z_]+) [0-9]+ms/\1 <ms>/' "$o/err.raw" > "$o/err"
  SP_EXTRA="$XDG_DATA_HOME/cel/samples.jsonl $T/update/*" sp_snapshot "$o"
}
_par_case() { # <name> [prep for the side-by-side run]
  _par_run "$R/serial/$1" serial
  _par_run "$R/side/$1" side "${2:-}"
}
# A step's time on a run's line, and every step's together, in ms.
_par_ms() { sed -nE "s/^steward step $2 ([0-9]+)ms.*/\1/p" "$R/$1/err.raw"; }
_par_sum() { awk '/^steward step [a-z_]+ [0-9]+ms/ { s += $4 } END { print s + 0 }' "$R/$1/err.raw"; }
_par_same() { # <name>
  local f
  for f in rc out err mail state; do
    if ! diff -u "$R/serial/$1/$f" "$R/side/$1/$f" > "$R/diff"; then
      echo "$1: side by side and in turn differ in $f:"; cat "$R/diff"; return 1
    fi
  done
  printf 'tick parity %s: rc %s, %s out, %s err, %s mail, %s state lines - same; in turn / side by side: wall %s / %sms, steps %s / %sms, afk_sweep %s / %sms, blocked_agents %s / %sms\n' \
    "$1" "$(cat "$R/side/$1/rc")" "$(wc -l < "$R/side/$1/out")" "$(wc -l < "$R/side/$1/err")" \
    "$(wc -l < "$R/side/$1/mail")" "$(wc -l < "$R/side/$1/state")" \
    "$(cat "$R/serial/$1/wall")" "$(cat "$R/side/$1/wall")" "$(_par_sum "serial/$1")" "$(_par_sum "side/$1")" \
    "$(_par_ms "serial/$1" afk_sweep)" "$(_par_ms "side/$1" afk_sweep)" \
    "$(_par_ms "serial/$1" blocked_agents)" "$(_par_ms "side/$1" blocked_agents)" >&2
}
_par_one_more_blocked() { # the same box, one more agent waiting on input
  sed -i 's/]}}$/,{"name":"gadget-worker","agent_status":"blocked","pane_id":"w9:p1","cwd":"x"}]}}/' "$T/roster.json"
}

test_steward_side_by_side_tick_matches_every_step_in_turn() {
  local R T c
  _par_box || { rm -rf "$R"; return 1; }
  # quiet: nobody on the roster, nothing in the mail
  _par_save; _par_case quiet
  # busy: core, the product's agent and a worker waiting on input, each in
  # its pane; an AFK that ran out
  _par_restore
  _par_roster core:idle:w1:p1 bundle-orch:idle:w2:p1 widget-worker:blocked:w3:p1
  ( source "$CEL_ROOT/lib/afk.sh"; cmd_afk on --until '2020-01-01T00:00:00Z' --reason asleep ) >/dev/null 2>&1
  _par_save; _par_case busy
  # again: the tick after, the AFK still said and every stamp-gated step
  # inside its interval (the box the busy tick left)
  _par_save; _par_case again
  # died: the product's agent is gone from its pane, which is still open
  _par_restore
  _par_roster core:idle:w1:p1 widget-worker:blocked:w3:p1
  printf 'w2 w2:p1\n' >> "$T/panes"
  printf '2000000300\n' > "$T/now"
  _par_save; _par_case died
  # broken: a roster entry that is not an agent - the blocked-agents step
  # fails as jq did (5), and the tick ends there, beside the AFK sweep
  _par_restore
  printf '{"result":{"agents":[1]}}\n' > "$T/roster.json"
  _par_save; _par_case broken
  for c in quiet busy again died broken; do
    _par_same "$c" || { rm -rf "$R"; return 1; }
  done
  # each case reached what it is for
  assert_contains "$(cat "$R/side/quiet/out")" "tick complete" || { cat "$R/side/quiet/out.raw" "$R/side/quiet/err.raw"; rm -rf "$R"; return 1; }
  assert_contains "$(cat "$R/side/busy/out")" "BLOCKED agent in w3:p1" || { cat "$R/side/busy/out.raw"; rm -rf "$R"; return 1; }
  assert_contains "$(cat "$R/side/busy/mail")" '"fp":"afk-expired"' || { cat "$R/side/busy/mail"; rm -rf "$R"; return 1; }
  assert_contains "$(cat "$R/side/busy/state")" "bundle-orch" || { cat "$R/side/busy/state"; rm -rf "$R"; return 1; }
  assert_contains "$(cat "$R/side/again/err")" "skipped (runs every" || { rm -rf "$R"; return 1; }
  assert_contains "$(cat "$R/side/died/mail")" "bundle-orch is not running" || { rm -rf "$R"; return 1; }
  assert_eq "$(cat "$R/side/broken/rc")" 5 || { cat "$R/side/broken/err"; rm -rf "$R"; return 1; }
  assert_eq "$(_stk_steps "$R/side/broken/err" | awk '{ print $NF }')" blocked_agents || { rm -rf "$R"; return 1; }
  # and a difference is seen: the busy box with one more agent waiting on
  # input, on the side-by-side run only
  _par_restore; _par_roster core:idle:w1:p1 bundle-orch:idle:w2:p1 widget-worker:blocked:w3:p1
  ( source "$CEL_ROOT/lib/afk.sh"; cmd_afk on --until '2020-01-01T00:00:00Z' --reason asleep ) >/dev/null 2>&1
  _par_save; _par_case doctored _par_one_more_blocked
  local said; said="$(_par_same doctored 2>/dev/null)" && { echo "a differing run read as the same"; rm -rf "$R"; return 1; }
  assert_contains "$said" "doctored: side by side and in turn differ in out:" || { rm -rf "$R"; return 1; }
  assert_contains "$(grep '^+' <<<"$said")" "BLOCKED agent in w9:p1 (x) - needs input" || { echo "$said"; rm -rf "$R"; return 1; }
  rm -rf "$R"
}

# ---- a PR waiting on the owner is not nudged -----------------------------------
# A PR linked to an open `cel decide` question (`--pr <repo>#<n>`) is blocked
# on the owner, so NO steward nudge about it - approved, changes, red, no
# ticket - goes out until the decision closes. An unlinked PR in the same repo
# is nudged as ever.
#   7 red, 9 approved, 11 changes requested, 12 no ticket: linked
#   8 red, 10 approved: unlinked
_decision_pr_fixture() {
  _orch_fixture
  mkdir -p "$T/bin"
  : > "$T/prompts"
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s' '[{"number":7,"headRefName":"WG-1-x","headRefOid":"h7","reviewDecision":"","isDraft":false,"statusCheckRollup":[{"conclusion":"FAILURE"}],"createdAt":"2020-01-01T00:00:00Z","reviews":[]},
             {"number":9,"headRefName":"WG-3-z","headRefOid":"h9","reviewDecision":"APPROVED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","reviews":[{"state":"APPROVED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h9"}}]},
             {"number":11,"headRefName":"WG-4-c","headRefOid":"h11","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","reviews":[{"state":"CHANGES_REQUESTED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h11"}}]},
             {"number":12,"headRefName":"noticket","headRefOid":"h12","reviewDecision":"","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","reviews":[]},
             {"number":10,"headRefName":"WG-5-a","headRefOid":"h10","reviewDecision":"APPROVED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","reviews":[{"state":"APPROVED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h10"}}]},
             {"number":8,"headRefName":"WG-2-y","headRefOid":"h8","reviewDecision":"","isDraft":false,"statusCheckRollup":[{"conclusion":"FAILURE"}],"createdAt":"2020-01-01T00:00:00Z","reviews":[]}]'
SH
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "agent get")    [ "\$3" = bundle-orch ] && exit 0 || exit 1 ;;
  "agent prompt") printf '%s\n' "\$3" >> "$T/prompts" ;;
esac
exit 0
SH
  chmod +x "$T/bin/gh" "$T/bin/herdr"
  _decision_card alpha d1 '[{"ref":"widget#7"},{"ref":"widget#9"},{"ref":"widget#11"},{"ref":"widget#12"}]' > "$(cmd_inbox path --workspace alpha)"
}
_decision_card() { # <ws> <id> <prs-json>: an open owner decision, as `cel decide ask` records it
  jq -nc --arg id "$2" --argjson prs "$3" '{id: $id, ts: "2020-01-01T00:00:00+00:00", to: "owner", from: "bundle-orch",
    asker: "bundle-orch", kind: "decision", title: ("top up the review bot account " + $id), options: [], context: "x", blocks: "", prs: $prs}'
}

test_steward_pr_held_matches_the_repo_name_forms() {
  _decision_pr_fixture
  _decision_card alpha d1 '[{"ref":"widget#7"}]' > "$(cmd_inbox path --workspace alpha)"
  _steward_held_prs_load
  local wsdir="$T/alpha"
  _steward_pr_held alpha "$wsdir" widget 7 || { echo "declared name"; rm -rf "$T"; return 1; }
  _steward_pr_held alpha "$wsdir" widget 70 && { echo "70 is not 7"; rm -rf "$T"; return 1; }
  _steward_pr_held alpha "$wsdir" gadget 7 && { echo "gadget is not widget"; rm -rf "$T"; return 1; }
  # identities of one repo, each as a decision would write it
  local id; for id in widget someone/widget Someone/Widget someone/widget.git git@github.com:someone/widget.git \
      https://github.com/someone/widget https://github.com/someone/widget.git ssh://git@github.com/someone/widget.git; do
    assert_eq "$(_steward_repo_id alpha "$wsdir" "$id")" "someone/widget" || { rm -rf "$T"; return 1; }
  done
  # Forgejo, plain http too (a host: http:// forge)
  assert_eq "$(_steward_repo_id x "" git@forge.example:someone/Gizmo.git)" "someone/gizmo"
  assert_eq "$(_steward_repo_id x "" http://forge.example/someone/gizmo)" "someone/gizmo"
  assert_eq "$(_steward_repo_id x "" ssh://git@forge.example:2222/someone/gizmo.git)" "someone/gizmo"
  # a bare name nobody declares is that workspace's own and nobody else's
  assert_eq "$(_steward_repo_id beta "" widget)" "beta:widget"
  rm -rf "$T"
}

# --- unledgered preview/dev servers: reported once per change of the SET ------
# A server is known by its unit, or a bare pid by its directory, command name
# and port (else script) - never the pid, memory or age - so a restarted dev
# server in the same directory on the same port is the same server. The
# summary goes to root (the first workspace's, as the orphan line does); each
# new server's line also goes to the agent whose directory it runs in.
_ul_fixture() {
  T="$(mktemp -d)"
  # the age floor is its own tests' (below); these are about identity and routing
  export CEL_SERVE_STATE="$T/state" CEL_SERVE_SYSTEMCTL="$T/systemctl" CEL_SERVE_PROC_DATA='' \
    CEL_SERVE_PROC_ROOT="$T/proc" CEL_CONFIG_FILE="$T/config.yaml" CEL_REGISTRY="$T/registry.yaml" CEL_UNLEDGERED_MIN_AGE_MIN=0
  mkdir -p "$CEL_SERVE_STATE" "$T/proc" "$T/alpha/repos/widget/web" "$T/alpha/products/bundle" "$T/alpha/.cel/solo/bundle" "$T/elsewhere"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CEL_SERVE_SYSTEMCTL"; chmod +x "$CEL_SERVE_SYSTEMCTL"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}, {name: slots, lane: builder}]\nproducts:\n  - {name: bundle, repos: [widget, slots]}\n' \
    > "$T/alpha/workspace.yaml"
  # the lane-owned repo is a checkout elsewhere, symlinked into repos/, with a
  # solo worktree of it and a review checkout beside it
  git init -q "$T/elsewhere/slots" && git -C "$T/elsewhere/slots" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  ln -s "$T/elsewhere/slots" "$T/alpha/repos/slots"
  git -C "$T/alpha/repos/slots" worktree add -q -b solo-x "$T/alpha/.cel/solo/bundle/CEL-x" 2>/dev/null
  git -C "$T/alpha/repos/slots" worktree add -q -b review-x "$T/elsewhere/slots-worktrees/review" 2>/dev/null
  mkdir -p "$T/alpha/.cel/solo/bundle/CEL-x/app" "$T/elsewhere/slots/web" "$T/elsewhere/slots-worktrees/review/web"
  : > "$T/sent"
  # one line per send: "<to> <workspace>\t<message>"; $T/inbox-down fails it
  cmd_inbox() {
    local to="$2" msg="$3" ws=""; shift 3
    while [ $# -gt 0 ]; do [ "$1" = --workspace ] && ws="$2"; shift; done
    printf '%s %s\t%s\n' "$to" "$ws" "$msg" >> "$T/sent"; [ ! -e "$T/inbox-down" ]
  }
}
_ul_down() {
  unset CEL_SERVE_STATE CEL_SERVE_SYSTEMCTL CEL_SERVE_PROC_DATA CEL_SERVE_PROC_ROOT CEL_CONFIG_FILE CEL_REGISTRY CEL_SERVE_ADOPT_DATA CEL_UNLEDGERED_MIN_AGE_MIN
  rm -rf "$T"
}
_ul_pid() { # <pid> <dir> [mb] [age] -> one bare-pid row
  printf '{"pid":%s,"port":5173,"memory_mb":%s,"age_seconds":%s,"worktree":"%s","command":"/usr/bin/node /x/vite --port 5173"}' \
    "$1" "${3:-240}" "${4:-4000}" "$2"
}
_ul_sent_to() { grep -c "^$1 " "$T/sent"; }

# Owner by git identity: a repo symlinked into repos/ from a checkout elsewhere
# (the server's cwd is resolved, so it is outside the workspace) and a review
# worktree beside that checkout are both the repo's - here its declared lane.
test_steward_unledgered_symlinked_repo_and_sibling_worktree_route_to_the_repo_owner() {
  _ul_fixture
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots/web")" "alpha bundle-builder" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-worktrees/review/web")" "alpha bundle-builder" || { _ul_down; return 1; }
  # a non-git directory outside every workspace is still root's
  assert_eq "$(_serve_dir_owner /srv/demo)" "alpha root outside"
  _ul_down
}

# No git identity - an empty path (git -C '' would answer for the steward's
# own cwd), a bare repo or .git dir, an unreadable dir - is the path rules'.
test_steward_unledgered_owner_without_git_identity_falls_back_to_path_rules() {
  _ul_fixture
  ( cd "$T/elsewhere/slots" && assert_eq "$(_serve_dir_owner '')" "alpha root outside" ) || { _ul_down; return 1; }
  git init -q --bare "$T/alpha/repos/widget/bare.git"
  assert_eq "$(_serve_dir_owner "$T/alpha/repos/widget/bare.git")" "alpha bundle-orch" || { _ul_down; return 1; }
  # the .git dir of the symlinked checkout lies under the repo's real root
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots/.git")" "alpha bundle-builder" || { _ul_down; return 1; }
  mkdir -p "$T/elsewhere/locked/web"; chmod 000 "$T/elsewhere/locked"
  if [ ! -r "$T/elsewhere/locked" ]; then
    assert_eq "$(_serve_dir_owner "$T/elsewhere/locked/web")" "alpha root outside" || { chmod 755 "$T/elsewhere/locked"; _ul_down; return 1; }
  fi
  chmod 755 "$T/elsewhere/locked"
  _ul_down
}

# The box's own layout (AH-261117): a repo checked out at ~/code/<repo> and
# symlinked into repos/, its worktrees in ~/code/<repo>-wt/<name>, and a dev
# server whose cwd is a data dir beside it (~/code/<repo>-local-cf-data, not
# git). A worktree is the repo's by git identity wherever it lives; a dir with
# none is the repo's when its path starts with the repo's real root or with
# "<real root>-", the longest such root winning.
test_steward_unledgered_symlinked_repo_worktrees_route_by_git_identity_anywhere() {
  _ul_fixture
  git -C "$T/alpha/repos/slots" worktree add -q -b wt-a "$T/elsewhere/slots-wt/local-abc" 2>/dev/null
  git -C "$T/alpha/repos/slots" worktree add -q -b wt-b "$T/scratch/review-x" 2>/dev/null
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-wt/local-abc")" "alpha bundle-builder" || { _ul_down; return 1; }
  # no shared prefix at all: git identity alone places it
  assert_eq "$(_serve_dir_owner "$T/scratch/review-x")" "alpha bundle-builder" || { _ul_down; return 1; }
  _ul_down
}
test_steward_unledgered_non_git_dir_beside_a_repo_routes_to_the_repo_owner() {
  _ul_fixture
  mkdir -p "$T/elsewhere/slots-local-cf-data/config" "$T/elsewhere/slotsy/x" "$T/elsewhere/slots-wt" \
    "$T/elsewhere/slots-release-abc" "$T/elsewhere/slots-data" "$T/elsewhere/slots-worktrees"
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-local-cf-data/config")" "alpha bundle-builder" || { _ul_down; return 1; }
  # the bare worktrees dir itself is no work tree, but it is "<root>-wt"
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-wt")" "alpha bundle-builder" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-worktrees")" "alpha bundle-builder" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-release-abc")" "alpha bundle-builder" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-data")" "alpha bundle-builder" || { _ul_down; return 1; }
  # "slotsy" is another name, not a sibling: no dash
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slotsy/x")" "alpha root outside" || { _ul_down; return 1; }
  _ul_down
}
# Only a KNOWN suffix makes a sibling the repo's: app-other-project is
# another project, not app's (owns_paths can claim it).
test_steward_unledgered_sibling_with_an_unknown_suffix_is_not_the_repos() {
  _ul_fixture
  printf 'name: alpha\nrepos: [{name: widget}, {name: slots, lane: builder}, {name: app}]\nproducts:\n  - {name: bundle, repos: [widget, slots, app]}\n' \
    > "$T/alpha/workspace.yaml"
  mkdir -p "$T/code/app" "$T/code/app-other-project/web" "$T/code/app-wt/x" "$T/elsewhere/slots-other"
  ln -s "$T/code/app" "$T/alpha/repos/app"
  assert_eq "$(_serve_dir_owner "$T/code/app-other-project/web")" "alpha root outside" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-other")" "alpha root outside" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/code/app-wt/x")" "alpha bundle-orch" || { _ul_down; return 1; }
  _ul_down
}
# A known suffix is the whole word or followed by a dash: app-database and
# app-releasenotes are other projects, app-data-1 and app-local-cf-data app's.
test_steward_unledgered_known_suffix_needs_a_dash_after_it() {
  _ul_fixture
  printf 'name: alpha\nrepos: [{name: widget}, {name: slots, lane: builder}, {name: app}]\nproducts:\n  - {name: bundle, repos: [widget, slots, app]}\n' \
    > "$T/alpha/workspace.yaml"
  mkdir -p "$T/code/app" "$T/code/app-database/x" "$T/code/app-releasenotes" "$T/code/app-localhost" \
    "$T/code/app-wtf" "$T/code/app-worktreesx" "$T/code/app-data-1/x" "$T/code/app-local-cf-data" \
    "$T/code/app-release-abc" "$T/code/app-local" "$T/code/app-data" "$T/code/app-release"
  ln -s "$T/code/app" "$T/alpha/repos/app"
  local d
  for d in app-database/x app-releasenotes app-localhost app-wtf app-worktreesx; do
    assert_eq "$(_serve_dir_owner "$T/code/$d")" "alpha root outside" || { echo "$d"; _ul_down; return 1; }
  done
  for d in app-data-1/x app-local-cf-data app-release-abc app-local app-data app-release; do
    assert_eq "$(_serve_dir_owner "$T/code/$d")" "alpha bundle-orch" || { echo "$d"; _ul_down; return 1; }
  done
  _ul_down
}
test_steward_unledgered_longest_repo_root_prefix_wins() {
  _ul_fixture
  # cf is checked out at slots-data, beside slots: its own root is longer
  # than slots' "<root>-data*"
  printf 'name: alpha\nrepos: [{name: widget}, {name: slots, lane: builder}, {name: cf}]\nproducts:\n  - {name: bundle, repos: [widget, slots, cf]}\n' \
    > "$T/alpha/workspace.yaml"
  mkdir -p "$T/elsewhere/slots-data/state" "$T/elsewhere/slots-data-local" "$T/elsewhere/slots-release-1"
  ln -s "$T/elsewhere/slots-data" "$T/alpha/repos/cf"
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-data/state")" "alpha bundle-orch" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-data-local")" "alpha bundle-orch" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-release-1")" "alpha bundle-builder" || { _ul_down; return 1; }
  _ul_down
}

# Anything else a repo's owner runs: repos[].owns_paths, globs in the
# committed workspace.yaml (~/ is the home dir, a relative one the
# workspace's; a dir under a match is matched). It decides before the path
# prefix does, never over git identity, and a local overlay cannot add one.
test_steward_unledgered_owns_paths_claims_a_dir_for_the_repo_owner() {
  _ul_fixture
  printf 'name: alpha\nrepos:\n  - {name: widget, owns_paths: ["~/tmp/widget-*", "/srv/widget-demo", "previews/widget-*", "%s/elsewhere/slots-data-widget*"]}\n  - {name: slots, lane: builder}\nproducts:\n  - {name: bundle, repos: [widget, slots]}\n' \
    "$T" > "$T/alpha/workspace.yaml"
  mkdir -p "$T/home/tmp/widget-preview/sub" "$T/alpha/previews/widget-1" "$T/elsewhere/slots-data-widget"
  assert_eq "$(HOME="$T/home" _serve_dir_owner "$T/home/tmp/widget-preview/sub")" "alpha bundle-orch" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner /srv/widget-demo)" "alpha bundle-orch" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner /srv/widget-demo-2)" "alpha root outside" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/alpha/previews/widget-1")" "alpha bundle-orch" || { _ul_down; return 1; }
  # over the prefix rule (slots-data* is slots'), not over git identity
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-data-widget")" "alpha bundle-orch" || { _ul_down; return 1; }
  printf 'name: alpha\nrepos:\n  - {name: widget, owns_paths: ["%s/elsewhere/slots/*"]}\n  - {name: slots, lane: builder}\nproducts:\n  - {name: bundle, repos: [widget, slots]}\n' \
    "$T" > "$T/alpha/workspace.yaml"
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots/web")" "alpha bundle-builder" || { _ul_down; return 1; }
  # the committed file only
  printf 'name: alpha\nrepos: [{name: widget}, {name: slots, lane: builder}]\nproducts:\n  - {name: bundle, repos: [widget, slots]}\n' > "$T/alpha/workspace.yaml"
  printf 'repos:\n  - {name: widget, owns_paths: ["/srv/widget-demo"]}\n' > "$T/alpha/workspace.local.yaml"
  assert_eq "$(_serve_dir_owner /srv/widget-demo)" "alpha root outside" || { _ul_down; return 1; }
  _ul_down
}

# A server in no workspace is the root's of the box's first workspace in
# registry ORDER (not by name); the report saying which is
# tests/steward-unledgered.test.sh's.
test_steward_unledgered_server_outside_every_workspace_names_the_root_told() {
  _ul_fixture
  mkdir -p "$T/zeta"; printf 'name: zeta\nrepos: []\n' > "$T/zeta/workspace.yaml"
  printf 'workspaces:\n  zeta: {path: "%s/zeta"}\n  alpha: {path: "%s/alpha"}\n' "$T" "$T" > "$CEL_REGISTRY"
  assert_eq "$(_serve_dir_owner /srv/shop)" "zeta root outside" || { _ul_down; return 1; }
  _ul_down
}

# --- a solo PR sent back: the recorded `changes` verdict -------------------------
# `cel pr review ... changes` lands in .cel/solo-reviews.json and never on the
# forge, so only this sweep can see it. The heads are the forge layer's (the gh
# stub is forge.sh's `gh`), never a branch.
SC_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
SC_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
_solo_changes_fixture() {
  source "$CEL_ROOT/lib/solo.sh"
  T="$(mktemp -d)"
  cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/lone" "$T/.cel"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"; registry_add demo "$T" ""
  mkdir -p "$CEL_INBOX_DIR"
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  : > "$T/mail"; : > "$T/gh.log"
  mail_record_to "$T/mail"
  solo_ready_prs() { :; }   # the approved half: tests/solo-visibility.test.sh
  _sc_head "$SC_A"
  cat > "$T/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/gh.log"
case "\$1 \$2" in
  "pr list") case "\$*" in *someone/widget*) cat "$T/list.json";; *) echo '[]';; esac;;
  "pr view") if [ -f "$T/reviews.json" ]; then cat "$T/reviews.json"; else echo '{"reviewDecision":"","reviews":[]}'; fi;;
  *) echo '{}';;
esac
EOF
  chmod +x "$T/gh"; export GH="$T/gh"
}
_sc_head() { # <head> [label...]: widget#7 is open at <head>, with those labels
  local h="$1"; shift
  jq -nc --arg h "$h" '[{number: 7, state: "OPEN", headRefOid: $h, headRefName: "AH-1-thing", baseRefName: "main",
    author: {login: "me"}, isDraft: false, mergeable: "MERGEABLE", labels: ($ARGS.positional | map({name: .}))}]' --args "$@" > "$T/list.json"
}
_sc_gh_calls() { grep -c . "$T/gh.log" || true; }
_sc_verdict() { # <verdict> <head>
  jq -nc --arg v "$1" --arg h "$2" '{"widget#7": {verdict: $v, by: "widget-pr-7-review", note: "the empty cart crashes", head: $h, at: "2026-11-08T10:00:00Z"}}' \
    > "$T/.cel/solo-reviews.json"
}

test_steward_nudges_a_solo_changes_verdict_once_per_head_and_rearms_on_a_new_head() {
  _solo_changes_fixture
  _sc_verdict changes "$SC_A"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 1
  assert_contains "$(cat "$T/mail")" "send bundle-orch"
  assert_contains "$(cat "$T/mail")" "widget#7 has a recorded \`changes\` verdict from widget-pr-7-review at its current head ${SC_A:0:12}"
  assert_contains "$(cat "$T/mail")" "the empty cart crashes"
  # the heads came through the forge layer: its list of this account's open PRs
  assert_contains "$(cat "$T/gh.log")" "pr list --repo someone/widget --state open --author @me"
  # once per head, however long it sits (five days) - and a head already
  # nudged costs no forge call at all, list or reviews
  sed -i "s/^\(solo-changes-[^ ]*\) [0-9]*\$/\1 $(( $(date +%s) - 432000 ))/" "$T/state"
  : > "$T/gh.log"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 1
  assert_eq "$(_sc_gh_calls)" 0
  # a push: the verdict no longer covers the head - nothing until it is re-reviewed
  _sc_head "$SC_B"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 1
  # changes again at the new head: a new fact, said once
  _sc_verdict changes "$SC_B"
  _steward_solo_sweep >/dev/null
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 2
  assert_contains "$(sed -n 2p "$T/mail")" "${SC_B:0:12}"
  # approved at the head: nothing more to say about changes
  _sc_verdict approved "$SC_B"
  rm -f "$T/state"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 2
  rm -rf "$T"
}

# A changes request GitHub already carries at that head is mailed by the review
# sweep's reviewDecision nudge; the recorded verdict is the same finding and is
# not said a second time - nor asked about again that day. A request on another
# head does not count.
test_steward_solo_changes_verdict_is_not_doubled_with_the_github_change_request() {
  _solo_changes_fixture
  _sc_verdict changes "$SC_A"
  jq -nc --arg h "$SC_A" '{reviewDecision: "CHANGES_REQUESTED", reviews: [{author: {login: "rev"}, state: "CHANGES_REQUESTED",
    commit: {oid: $h}, submittedAt: "2026-11-08T09:00:00Z"}]}' > "$T/reviews.json"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail" || true)" 0
  assert_contains "$(cat "$T/gh.log")" "pr view 7 --repo someone/widget --json reviewDecision,reviews"
  # the next tick asks the forge nothing: no list, no reviews
  : > "$T/gh.log"
  _steward_solo_sweep >/dev/null
  assert_eq "$(_sc_gh_calls)" 0
  rm -f "$T/state"
  jq -nc --arg h "$SC_B" '{reviewDecision: "CHANGES_REQUESTED", reviews: [{author: {login: "rev"}, state: "CHANGES_REQUESTED",
    commit: {oid: $h}, submittedAt: "2026-11-08T09:00:00Z"}]}' > "$T/reviews.json"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 1
  rm -rf "$T"
}

# Silenced exactly as the review sweep is: an open owner card on the PR
# (decided before any forge call), or a `hold`/`superseded` label. A PR set
# aside, or one no longer open, is looked at again after a day, not every tick.
test_steward_solo_changes_verdict_is_silenced_by_an_owner_card_or_a_leave_it_label() {
  _solo_changes_fixture
  _sc_verdict changes "$SC_A"
  printf '%s\n' '{"id":"d1","ts":"2026-11-08T00:00:00+00:00","to":"owner","from":"bundle-orch","asker":"bundle-orch","kind":"decision","title":"pay the review bot","options":[],"context":"x","blocks":"","prs":[{"ref":"widget#7"}]}' \
    > "$CEL_INBOX_DIR/demo.jsonl"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail" || true)" 0
  assert_eq "$(_sc_gh_calls)" 0
  # the card closes, but the PR is labelled Hold: still nothing, and no reviews call
  : > "$CEL_INBOX_DIR/demo.jsonl"
  _sc_head "$SC_A" Hold
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail" || true)" 0
  assert_eq "$(grep -c 'pr view' "$T/gh.log" || true)" 0
  : > "$T/gh.log"
  _sc_head "$SC_A"
  _steward_solo_sweep >/dev/null
  assert_eq "$(_sc_gh_calls)" 0
  assert_eq "$(grep -c . "$T/mail" || true)" 0
  # a day on, the label gone: the verdict is news again, said once
  sed -i "s/^\(solo-changes-idle-[^ ]*\) [0-9]*\$/\1 $(( $(date +%s) - 90000 ))/" "$T/state"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c . "$T/mail")" 1
  # a lingering verdict for a PR that is no longer open: one list, then quiet
  jq -nc --arg h "$SC_B" '{"widget#5": {verdict: "changes", by: "r", head: $h}}' > "$T/.cel/solo-reviews.json"
  : > "$T/gh.log"
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c 'pr list' "$T/gh.log")" 1
  _steward_solo_sweep >/dev/null
  assert_eq "$(grep -c 'pr list' "$T/gh.log")" 1
  assert_eq "$(grep -c . "$T/mail")" 1
  rm -rf "$T"
}

# --- feature teams ---------------------------------------------------------------
# Read from the team's own files only (T2's .cel/teams/<feature>/ format). The
# lead hears about a reservation nobody confirmed and a verdict a newer
# candidate outdated - once each - and nothing is ever retired.
TM_H1=1111111111111111111111111111111111111111
TM_H2=2222222222222222222222222222222222222222
TM_H3=3333333333333333333333333333333333333333
_team_fixture() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha/.cel/teams" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}]\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
}
_tm_iso() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
_tm_dir() { printf '%s/alpha/.cel/teams/%s' "$T" "$1"; }
_tm_member() { # <alias> <role> <state> <created-secs-ago>
  jq -nc --arg a "$1" --arg r "$2" --arg s "$3" --arg c "$(_tm_iso "$4")" \
    '{alias: $a, role: $r, focus: null, repo: "widget", branch: null, worktree: null, base_sha: null, owns: [], state: $s, model: null, created: $c}'
}
_tm_team() { # <feature> <state> <member-json>...
  local f="$1" st="$2"; shift 2
  mkdir -p "$(_tm_dir "$f")"
  printf '%s\n' "$@" | jq -s --arg f "$f" --arg s "$st" --arg c "$(_tm_iso 7200)" \
    '{feature: $f, product: "bundle", workspace: "alpha", lead: "bundle-orch", repos: ["widget"], created: $c, state: $s, members: .}' \
    > "$(_tm_dir "$f")/team.json"
}
_tm_event() { # <feature> <type> <data-json> <secs-ago>
  jq -nc --arg ts "$(_tm_iso "$4")" --arg t "$2" --argjson d "$3" '{ts: $ts, by: "bundle-orch", type: $t, data: $d}' \
    >> "$(_tm_dir "$1")/events.jsonl"
}
_tm_lead_mail() { jq -r 'select(.to == "bundle-orch" and .from == "steward") | .message' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null || true; }

test_steward_team_nudges_the_lead_once_about_a_member_reserved_over_ten_minutes() {
  _team_fixture
  _tm_team checkout open \
    "$(_tm_member bundle-checkout-builder builder reserved 900)" \
    "$(_tm_member bundle-checkout-qa qa reserved 1500)" \
    "$(_tm_member bundle-checkout-design design ready 3600)"
  _tm_event checkout member.reserved '{"alias":"bundle-checkout-builder","role":"builder"}' 900
  # reserved 25 minutes ago, but reserved AGAIN two minutes ago: that is the reservation
  _tm_event checkout member.reserved '{"alias":"bundle-checkout-qa","role":"qa"}' 1500
  _tm_event checkout member.reserved '{"alias":"bundle-checkout-qa","role":"qa"}' 120
  # a closed team is history: its stale reservation says nothing
  _tm_team shipped closed "$(_tm_member bundle-shipped-builder builder reserved 9000)"
  local before; before="$(cat "$(_tm_dir checkout)/team.json")"
  _steward_team_sweep >/dev/null
  _steward_team_sweep >/dev/null
  local mail; mail="$(_tm_lead_mail)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'reserved' || true)" 1
  assert_contains "$mail" "team checkout: member bundle-checkout-builder (builder) has been reserved for 15m"
  assert_contains "$mail" "cel team retire checkout bundle-checkout-builder"
  case "$mail" in *bundle-checkout-qa*|*bundle-shipped*|*design*) echo "nudged about a member that is fine: $mail"; return 1;; esac
  # it retires nothing: the team's files are exactly as they were
  assert_eq "$(cat "$(_tm_dir checkout)/team.json")" "$before"
  # a fresh reservation of the same member is a new fact once it, too, is overdue
  _tm_event checkout member.reserved '{"alias":"bundle-checkout-builder","role":"builder"}' 660
  _steward_team_sweep >/dev/null
  assert_eq "$(_tm_lead_mail | grep -c 'bundle-checkout-builder (builder) has been reserved for 11m' || true)" 1
  rm -rf "$T"
}

test_steward_team_nudges_the_lead_once_per_candidate_about_a_stale_verdict() {
  _team_fixture
  _tm_team checkout open "$(_tm_member bundle-checkout-qa qa working 3600)"
  _tm_event checkout candidate.updated "{\"repo\":\"widget\",\"head\":\"$TM_H1\"}" 3000
  _tm_event checkout candidate.updated "{\"repo\":\"widget\",\"head\":\"$TM_H2\"}" 100
  # qa judged H1 only; the reviewer judged H1, then H2 (its latest covers the candidate)
  jq -n --arg h1 "$TM_H1" --arg h2 "$TM_H2" --arg a "$(_tm_iso 2000)" --arg b "$(_tm_iso 50)" '[
    {role: "qa", focus: "browser", repo: "widget", head: $h1, verdict: "pass", by: "bundle-checkout-qa", at: $a, evidence: []},
    {role: "reviewer", focus: "security", repo: "widget", head: $h1, verdict: "changes", by: "widget-pr-7-review", at: $a, evidence: []},
    {role: "reviewer", focus: "security", repo: "widget", head: $h2, verdict: "pass", by: "widget-pr-7-review", at: $b, evidence: []},
    {role: "qa", focus: "browser", repo: "gadget", head: $h1, verdict: "pass", by: "bundle-checkout-qa", at: $a, evidence: []}]' \
    > "$(_tm_dir checkout)/verdicts.json"
  _steward_team_sweep >/dev/null
  _steward_team_sweep >/dev/null
  local mail; mail="$(_tm_lead_mail)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'candidate is now' || true)" 1
  assert_contains "$mail" "team checkout: widget's candidate is now ${TM_H2:0:12}, but these verdicts are for older heads: qa/browser pass at ${TM_H1:0:12} - "
  case "$mail" in *reviewer/security*|*gadget*) echo "a verdict at the candidate, or a repo with no candidate, was called stale: $mail"; return 1;; esac
  # the next candidate re-arms it, and now both verdicts are behind
  _tm_event checkout candidate.updated "{\"repo\":\"widget\",\"head\":\"$TM_H3\"}" 10
  _steward_team_sweep >/dev/null
  mail="$(_tm_lead_mail)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'candidate is now' || true)" 2
  assert_contains "$mail" "candidate is now ${TM_H3:0:12}, but these verdicts are for older heads: qa/browser pass at ${TM_H1:0:12}, reviewer/security pass at ${TM_H2:0:12}"
  rm -rf "$T"
}

# b292: a stale row whose repo is empty keeps its candidate and verdicts in their cells (the writer puts `-`
# for the repo): the lead hears the candidate it was given and the verdict it was outdated by.
test_steward_team_stale_verdict_with_no_repo_keeps_its_head_in_place() {
  _team_fixture
  _tm_team checkout open "$(_tm_member bundle-checkout-qa qa working 3600)"
  _tm_event checkout candidate.updated "{\"repo\":\"\",\"head\":\"$TM_H2\"}" 100
  jq -n --arg h1 "$TM_H1" --arg a "$(_tm_iso 2000)" '[
    {role: "qa", focus: "browser", repo: "", head: $h1, verdict: "pass", by: "bundle-checkout-qa", at: $a, evidence: []}]' \
    > "$(_tm_dir checkout)/verdicts.json"
  _steward_team_sweep >/dev/null
  local mail; mail="$(_tm_lead_mail)"
  assert_contains "$mail" "candidate is now ${TM_H2:0:12}, but these verdicts are for older heads: qa/browser pass at ${TM_H1:0:12}"
  rm -rf "$T"
}

# A team file the steward cannot read is reported to root - not skipped as if
# the team were healthy - once per change, and taken down when it reads again.
# One broken team does not stop the sweep over the others.
test_steward_team_reports_a_malformed_team_json_and_clears_it_when_fixed() {
  _team_fixture
  mkdir -p "$(_tm_dir broken)"; printf '{"feature": "broken", "members": [' > "$(_tm_dir broken)/team.json"
  _tm_team checkout open "$(_tm_member bundle-checkout-builder builder reserved 900)"
  local out; out="$(_steward_team_sweep)"
  assert_contains "$out" "team alpha/broken: team.json does not parse"
  _steward_team_sweep >/dev/null
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_eq "$(printf '%s\n' "$open" | grep -c 'team broken' || true)" 1
  assert_contains "$open" "team broken in alpha: team.json does not parse"
  assert_contains "$(_tm_lead_mail)" "bundle-checkout-builder (builder) has been reserved"
  # the right shape, wrong content is still not a team the steward can read
  printf '{"feature":"broken","product":"bundle","members":[{"role":"builder","state":"reserved"}]}\n' > "$(_tm_dir broken)/team.json"
  _steward_team_sweep >/dev/null
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "a team.json member has no alias or state"
  _tm_team broken open "$(_tm_member bundle-broken-qa qa ready 60)"
  printf 'not json' > "$(_tm_dir broken)/verdicts.json"
  _steward_team_sweep >/dev/null
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "verdicts.json does not parse"
  rm -f "$(_tm_dir broken)/verdicts.json"
  _steward_team_sweep >/dev/null
  assert_eq "$(cmd_inbox open --for root --workspace alpha | grep -c 'team broken' || true)" 0
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared: team broken in alpha reads cleanly again"
  rm -rf "$T"
}

# A team raised as unreadable and then deleted - its directory, or the whole
# teams folder - takes its item down with it; nothing is left open for a team
# that no longer exists.
test_steward_team_clears_the_item_of_a_bad_team_that_was_removed() {
  _team_fixture
  mkdir -p "$(_tm_dir broken)" "$(_tm_dir torn)"
  printf 'not json' > "$(_tm_dir broken)/team.json"
  printf 'not json' > "$(_tm_dir torn)/team.json"
  _steward_team_sweep >/dev/null
  assert_eq "$(cmd_inbox open --for root --workspace alpha | grep -c 'team broken\|team torn' || true)" 2
  rm -rf "$(_tm_dir broken)"
  _steward_team_sweep >/dev/null
  assert_eq "$(cmd_inbox open --for root --workspace alpha | grep -c 'team broken' || true)" 0
  assert_eq "$(cmd_inbox open --for root --workspace alpha | grep -c 'team torn' || true)" 1
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared: team broken in alpha is gone (no team.json any more)"
  rm -rf "$T/alpha/.cel/teams"
  _steward_team_sweep >/dev/null
  assert_eq "$(cmd_inbox open --for root --workspace alpha | grep -c 'team torn' || true)" 0
  assert_eq "$(grep -c '^team-bad/' "$T/state" || true)" 0
  rm -rf "$T"
}

# THE BASH STEPS THE TICK STILL RUNS, AND NOTHING OF gc's. The solo sweep,
# the team sweep and the duplicate-runtime check run through the tick's
# bridge shell from lib/steward-legacy.sh, and that shell never loads
# lib/gc.sh: gc has a bridge of its own (rust/crates/cel-gc). What the shell
# holds is read once every library is in, by the suite's stub file, which
# the bridge sources after them.
test_steward_bridge_runs_the_bash_steps_without_loading_gc() {
  _team_fixture
  _tm_team checkout open "$(_tm_member bundle-checkout-builder builder reserved 900)"
  _tm_event checkout member.reserved '{"alias":"bundle-checkout-builder","role":"builder"}' 900
  cat > "$T/stubs.sh" <<EOF
if [ -n "\${_CEL_GC:-}" ] || declare -F gc_bridge_init reviewer_retire_target >/dev/null 2>&1; then echo gc >> "$T/loaded"; fi
if declare -F _steward_solo_sweep _steward_team_sweep _steward_lane_duplicates >/dev/null; then echo legacy >> "$T/loaded"; fi
EOF
  local s
  for s in solo_sweep team_sweep lane_duplicates; do
    _step "$s" > "$T/$s.out" 2>&1 || { echo "steward step $s failed:"; cat "$T/$s.out"; rm -rf "$T"; return 1; }
  done
  assert_eq "$(sort -u "$T/loaded" | paste -sd, -)" "legacy" || { rm -rf "$T"; return 1; }
  # and the team sweep did its job from there
  assert_contains "$(_tm_lead_mail)" "team checkout: member bundle-checkout-builder (builder) has been reserved for 15m"
  rm -rf "$T"
}
