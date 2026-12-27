# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# THE QUOTA STEP (rust/crates/cel-steward/src/steps/quota.rs), run as `cel
# steward --step quota` against a fixture box. The credit and the veto are
# lib/quota.sh's and are stubbed through the bridge's suite seam
# (CEL_BRIDGE_TEST_STUBS): $SP_FX/credit.<provider> is a provider's balance,
# absent is unknown; every workspace but gamma shares one account key.
_quota_box() {
  sp_setup || return 1
  local ws
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  for ws in alpha beta gamma; do
    mkdir -p "$SP_FX/$ws"
    printf '  %s: {path: "%s/%s"}\n' "$ws" "$SP_FX" "$ws" >> "$CEL_REGISTRY"
  done
  # alpha and beta route to deepseek and openrouter; gamma routes nowhere
  # that has a balance (a dry account nobody routes to vetoes nothing)
  printf 'name: alpha\nworker_profiles:\n  cheap: {runtime: omp, model: deepseek/deepseek-chat}\nreview: {model: openrouter/x}\n' \
    > "$SP_FX/alpha/workspace.yaml"
  cp "$SP_FX/alpha/workspace.yaml" "$SP_FX/beta/workspace.yaml"
  sed -i 's/^name: alpha/name: beta/' "$SP_FX/beta/workspace.yaml"
  printf 'name: gamma\nworker_profiles:\n  cheap: {runtime: omp, model: other/model}\n' > "$SP_FX/gamma/workspace.yaml"
  export CEL_MANIFEST="$SP_FX/agents.yaml"
  printf 'providers:\n  deepseek:\n    balance: {unit: usd, floor: "1"}\n  openrouter:\n    balance: {unit: usd, floor: "1"}\n  nobalance: {}\n' \
    > "$CEL_MANIFEST"
  printf '%s\n' -0.24 > "$SP_FX/credit.deepseek"
  cat > "$SP_STUBS" <<EOF
quota_remaining() { if [ -f "$SP_FX/credit.\$1" ]; then cat "$SP_FX/credit.\$1"; else return 1; fi; }
quota_vetoed() { awk -v r="\$2" 'BEGIN { exit !(r+0 < 1) }'; }
provider_get() { printf 'https://example.invalid/billing'; }
_quota_key() { case "\$2" in */gamma) printf 'g-key' ;; *) printf 'a-key' ;; esac; }
EOF
}
_quota() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step quota; }
_open() { cmd_inbox open --for root --workspace "${1:-alpha}" 2>/dev/null; }

# Three ticks with the window forced open: ONE open item, counted three times.
test_quota_raises_one_item_for_a_condition_that_persists() {
  _quota_box || { sp_teardown; return 1; }
  local i
  for i in 1 2 3; do CEL_STEWARD_WINDOW=0 _quota >/dev/null 2>&1; done
  local open; open="$(_open)"
  assert_eq "$(printf '%s\n' "$open" | wc -l)" "1" || { sp_teardown; return 1; }
  assert_contains "$open" "×3" || { sp_teardown; return 1; }
  assert_contains "$open" "deepseek" || { sp_teardown; return 1; }
  # beta shares alpha's account: said once, in alpha
  assert_eq "$(_open beta)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# ...and when the credit comes back - above the floor, or comfortably so -
# the steward takes its own blocker down and says so.
test_quota_clears_a_condition_that_stopped_being_true() {
  local credit
  for credit in 42.00 5.00; do
    _quota_box || { sp_teardown; return 1; }
    CEL_STEWARD_WINDOW=0 _quota >/dev/null 2>&1
    assert_contains "$(_open)" "deepseek" || { sp_teardown; return 1; }
    printf '%s\n' "$credit" > "$SP_FX/credit.deepseek"
    CEL_STEWARD_WINDOW=0 _quota >/dev/null 2>&1
    assert_eq "$(_open)" "" || { sp_teardown; return 1; }
    local mail; mail="$(cmd_inbox read --for root --workspace alpha --all 2>/dev/null)"
    assert_contains "$mail" "cleared: deepseek credit is $credit (floor 1) - back above the floor" || { sp_teardown; return 1; }
    sp_teardown
  done
}

# A dry account that no profile routes to vetoes nothing, so it is not a
# blocker - and an item raised for it earlier is taken down.
test_quota_stays_quiet_about_a_dry_provider_nobody_routes_to() {
  _quota_box || { sp_teardown; return 1; }
  CEL_STEWARD_WINDOW=0 _quota >/dev/null 2>&1
  assert_contains "$(_open)" "deepseek" || { sp_teardown; return 1; }
  printf 'name: alpha\nworker_profiles:\n  cheap: {runtime: omp, model: openrouter/deepseek/deepseek-chat}\n' > "$SP_FX/alpha/workspace.yaml"
  CEL_STEWARD_WINDOW=0 _quota >/dev/null 2>&1
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all 2>/dev/null)" "no profile in alpha routes to it" || { sp_teardown; return 1; }
  sp_teardown
}

# The same box through the bash `_steward_quota` and the native step: what
# each said, mailed and recorded is the same, case by case.
test_quota_rust_matches_the_bash() {
  _quota_box || { sp_teardown; return 1; }
  printf '%s\n' 2.50 > "$SP_FX/credit.openrouter"
  # first: dry and raised (beta deduped onto alpha's account), openrouter low
  sp_save
  sp_case first quota
  # again: inside the window, said on stdout but not raised again
  sp_restore; _quota >/dev/null 2>&1
  sp_save; sp_case again quota
  # recovered: back above the floor, the open item cleared
  printf '%s\n' 42.00 > "$SP_FX/credit.deepseek"
  sp_save; sp_case recovered quota
  # unrouted: alpha stops routing to deepseek while its item is open
  sp_restore; printf '%s\n' -0.24 > "$SP_FX/credit.deepseek"
  printf 'name: alpha\nworker_profiles:\n  cheap: {runtime: omp, model: other/x}\n' > "$SP_FX/alpha/workspace.yaml"
  sp_save; sp_case unrouted quota
  # unknown: no reading for any provider says nothing at all
  sp_restore; rm -f "$SP_FX"/credit.*
  sp_save; sp_case unknown quota
  local c
  for c in first again recovered unrouted unknown; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got first out)" "alpha: deepseek has -0.24 usd left (floor 1) - workers routed there are VETOED" || { sp_teardown; return 1; }
  assert_contains "$(sp_got first out)" "alpha: openrouter is down to 2.50 usd (floor 1) - running low" || { sp_teardown; return 1; }
  assert_contains "$(sp_got first mail)" '"fp":"quota-dry-deepseek"' || { sp_teardown; return 1; }
  [ "$(grep -c 'quota-dry-deepseek' "$T/new.r/again/mail")" = "$(grep -c 'quota-dry-deepseek' "$T/new.r/first/mail")" ] \
    || { echo "raised again inside the window"; sp_teardown; return 1; }
  assert_contains "$(sp_got recovered mail)" "cleared: deepseek credit is 42.00" || { sp_teardown; return 1; }
  assert_contains "$(sp_got unrouted mail)" "no profile in alpha routes to it" || { sp_teardown; return 1; }
  assert_eq "$(sp_got unknown out)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# THE PROVIDER LIST IS ASKED ONCE A PASS (b281): the manifest's providers are the same for every workspace, so the step
# asks for them at the first workspace and keeps the answer for the pass. A read that failed is asked again at the next
# workspace, and is never kept: the next pass asks again too.
test_quota_asks_the_manifest_providers_once_a_pass_and_again_after_a_failed_read() {
  _quota_box || { sp_teardown; return 1; }
  # registry.sh and profiles.sh source yaml.sh when a bridge call first needs them, which would redefine _yqr after this
  # stub: they are sourced here first, and the real _yqr is kept under another name for every other query (the registry's)
  cat >> "$SP_STUBS" <<EOF
. "$CEL_ROOT/lib/registry.sh"; . "$CEL_ROOT/lib/profiles.sh"
eval "\$(declare -f _yqr | sed '1s/^_yqr /_yqr_real /')"
_yqr() { case "\$*" in *balance*) printf x >> "$SP_FX/yqr.log"
  if [ -f "$SP_FX/yqr.fail" ]; then rm -f "$SP_FX/yqr.fail"; return 1; fi
  printf 'deepseek\nopenrouter\n' ;; *) _yqr_real "\$@" ;; esac; }
EOF
  : > "$SP_FX/yqr.log"
  CEL_STEWARD_WINDOW=0 _quota >/dev/null 2>&1
  assert_eq "$(wc -c < "$SP_FX/yqr.log")" 1 || { sp_teardown; return 1; }
  touch "$SP_FX/yqr.fail"
  CEL_STEWARD_WINDOW=0 _quota >/dev/null 2>&1
  # the failed first read is asked again at beta, which keeps it; gamma is not asked again
  assert_eq "$(wc -c < "$SP_FX/yqr.log")" 3 || { sp_teardown; return 1; }
  sp_teardown
}

# --- b281: the two steps on REAL readers, against origin/main, state by state -------------------------
#
# origin/main's code for these steps is c2447826f (#939): a checkout of it runs under this runtime with its own libraries
# (CEL_ROOT), and this checkout runs beside it. Both start every case from the same saved box: the same HOME sign-ins,
# the same vault and pools, the same usage cache, and the same provider stub of tests/lib/quota-stub.sh (no stubbed
# function). The clock is fixed in the readings (resets in 2099, or in 2001 once passed), and the detached quota refresh
# is kept off (a fresh reading). Stdout, stderr, mails and state records must be equal in every case; a case's words are
# printed as a note so the log shows what the owner and core would read.
_b281_id() { printf '%s' "$1" | sha256sum | cut -c1-6; } # the account id gateway.sh gives a uuid
# THE CODEX READING WITH ABSOLUTE RESETS (its own shape has resets_in_seconds, which each side would turn into a reset
# of its own clock: two reads a second apart would then say two different times, and that is the clock, not the rules)
_b281_codex() { # <primary %> <secondary %>
  jq -nc --argjson a "$1" --argjson b "$2" '{rate_limits: {primary: {used_percent: $a, window_minutes: 300, resets_at: "2099-09-18T09:00:00Z"},
    secondary: {used_percent: $b, window_minutes: 10080, resets_at: "2099-09-19T19:00:00Z"}, plan_type: "pro"}}'
}
# a case that differs from origin/main is named, and the rest still run: the test fails at the end with every name
_B281_BAD=""
_b281_row() { # <vault number> <used percent|login>: the vault sign-in's usage row, as the pools read it
  local n="$1" f a="uuid-widget-$1" l="seat$1@example.invalid"
  f="$(_sub_cache_file claude "$a" "claude-aa00000$n-seat$n@example.invalid.json")"
  if [ "$2" = login ]; then
    jq -nc --arg a "$a" --arg l "$l" '{provider: "claude", account: $a, label: $l, source: "gateway", windows: [],
      extra: {state: "needs_login", reason: "needs login: cel gateway login claude"}}' > "$f"
  else
    jq -nc --arg a "$a" --arg l "$l" --argjson u "$2" '{provider: "claude", account: $a, label: $l, source: "gateway",
      windows: [{name: "5h", scope: null, used_pct: $u, resets_at: "2099-09-18T09:00:00Z"}],
      extra: {state: "enabled", reason: ""}}' > "$f"
  fi
}
_b281_box() {
  sp_setup || return 1
  export CEL_SUB_TTL=0 CEL_QUOTA_TTL=0 CEL_QUOTA_REFRESH_SECS=999999 ALPHA_KEY=fixture-alpha-key
  export CEL_GATEWAY_STATE="$SP_FX/gateway"
  # shellcheck source=tests/lib/quota-stub.sh
  source "$CEL_ROOT/tests/lib/quota-stub.sh"
  # shellcheck source=lib/quota.sh
  . "$CEL_ROOT/lib/quota.sh"
  mkdir -p "$HOME/.pi/agent" "$HOME/.claude" "$HOME/.codex" "$SP_FX/gateway/auth" "$SP_FX/cache/cel" "$SP_FX/alpha"
  jq -nc --arg t "$PI_TOKEN" '{anthropic: {access: $t, refresh: "r"}}' > "$HOME/.pi/agent/auth.json"
  jq -nc --arg t "$CC_TOKEN" '{claudeAiOauth: {accessToken: $t, scopes: ["user:inference"]}}' > "$HOME/.claude/.credentials.json"
  jq -nc --arg t "$CX_TOKEN" --arg a "$CX_ACCOUNT" '{auth_mode: "chatgpt", tokens: {access_token: $t, account_id: $a}}' > "$HOME/.codex/auth.json"
  # the vault: sign-ins 1 and 3 enabled, 2 disabled, and one file that is no JSON
  local s d
  for s in 1 2 3; do
    d=false; [ "$s" != 2 ] || d=true
    jq -nc --arg u "uuid-widget-$s" --arg e "seat$s@example.invalid" --argjson d "$d" \
      '{type: "claude", access_token: "fixture", refresh_token: "fixture", account_uuid: $u, email: $e, disabled: $d,
        expired: "2099-01-01T00:00:00Z", account: {uuid: $u, email_address: $e}}' \
      > "$SP_FX/gateway/auth/claude-aa00000$s-seat$s@example.invalid.json"
  done
  printf 'not json' > "$SP_FX/gateway/auth/claude-aa000004-seat4@example.invalid.json"
  # pools: work holds sign-ins 1 and 2 (2 is disabled); personal holds 1 (in two pools) and 3; empty holds none
  printf 'gateway:\n  pools:\n    work: { accounts: ["%s", "%s"] }\n    personal: { accounts: ["%s", "%s"] }\n    empty: { accounts: [] }\n  default_pool: work\n' \
    "$(_b281_id uuid-widget-1)" "$(_b281_id uuid-widget-2)" "$(_b281_id uuid-widget-1)" "$(_b281_id uuid-widget-3)" > "$CEL_CONFIG_FILE"
  printf '{"applied": true}\n' > "$SP_FX/gateway/pools-applied.json"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  printf 'name: alpha\nworker_profiles:\n  cheap: {runtime: omp, model: alpha/m}\n' > "$SP_FX/alpha/workspace.yaml"
  # a reading taken now, so the detached refresh is not due (the steward's own reads are the ones compared)
  printf '{"at": %s, "doc": {}, "pool_view": null, "failed": null}\n' "$(date +%s)" > "$SP_FX/cache/cel/quota-reading.json"
  export CEL_MANIFEST="$SP_FX/agents.yaml"
}
# both steps of one case, origin's and this checkout's, from the box as the last case left it
_b281_origin() { # <out dir> <step>: origin/main's libraries under this runtime
  local o="$1" step="$2" rc=0
  mkdir -p "$o"
  CEL_ROOT="$T/old" CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$T/old/bin/cel" steward --step "$step" >"$o/out" 2>"$o/err.raw" || rc=$?
  grep -vE "^steward step $step [0-9]+ms( failed \(exit [0-9]+\))?$" "$o/err.raw" > "$o/err" || true
  sed -i "s#$T/old#<root>#g" "$o/out" "$o/err"
  printf '%s\n' "$rc" > "$o/rc"
  sp_snapshot "$o"
}
_b281_case() { # <case> <step>: the case's two sides, then the comparison
  sp_restore; _b281_origin "$T/old.r/$1" "$2"
  sp_restore; sp_new "$T/new.r/$1" "$2"
  sed -i "s#$CEL_ROOT#<root>#g" "$T/new.r/$1/out" "$T/new.r/$1/err"
  echo "note: $1: $(tr '\n' ' ' < "$T/new.r/$1/out" | cut -c1-240) | $(tr '\n' ' ' < "$T/new.r/$1/err" | cut -c1-240)" >&2
  sp_same "$1" || return 1
}
# one timeline case: the stub's bodies (pi, claude-code, codex), a failure status or -, the provider's balance answer
_b281_go() { # <case> <pi> <claude-code> <codex> <fail status|-> <balance: stub|closed|-> ...
  local c="$1"
  _quota_stub_stop
  if [ "$5" = - ]; then rm -f "$T/fail"; else printf '%s' "$5" > "$T/fail"; fi
  _quota_stub_server "$2" "$4" "$3" || return 1
  if [ "$6" = closed ]; then
    export CEL_SUB_ANTHROPIC_URL="http://127.0.0.1:9/api/oauth/usage" CEL_SUB_CODEX_URL="http://127.0.0.1:9/codex-wham/usage"
  fi
  local url="$CEL_SUB_CODEX_URL"
  [ "$6" != closed ] || url="http://127.0.0.1:9/codex-wham/usage"
  printf 'providers:\n  alpha:\n    key_env: ALPHA_KEY\n    balance: {url: "%s", jq: ".rate_limits.primary.used_percent | 100 - .", unit: usd, floor: 5}\n' "$url" > "$CEL_MANIFEST"
  local k
  for k in subscriptions quota; do
    sp_save
    _b281_case "$c-$k" "$k" || _B281_BAD="$_B281_BAD $c-$k"
  done
  sp_save
}
test_subscriptions_and_quota_match_origin_mains_state_by_state() {
  local SP_BASE=c2447826f70d5831a05f977a845f3e6baad3830b
  _b281_box || { sp_teardown; return 1; }
  local fresh_pi fresh_cc fresh_cx t0=$SECONDS
  fresh_pi="$(_claude_body 16)"; fresh_cc="$(_claude_body 30)"; fresh_cx="$(_b281_codex 9 62)"
  _b281_row 1 40; _b281_row 3 40
  _b281_go fresh "$fresh_pi" "$fresh_cc" "$fresh_cx" - stub || { sp_teardown; return 1; }
  _b281_go stale "$fresh_pi" "$fresh_cc" "$fresh_cx" 503 stub || { sp_teardown; return 1; }
  _b281_go stale-again "$fresh_pi" "$fresh_cc" "$fresh_cx" 503 stub || { sp_teardown; return 1; }
  _b281_row 1 login
  _b281_go dead-signin "$fresh_pi" "$fresh_cc" "$fresh_cx" 401 stub || { sp_teardown; return 1; }
  _b281_row 1 40
  _b281_go no-answer "$fresh_pi" "$fresh_cc" "$fresh_cx" - closed || { sp_teardown; return 1; }
  _b281_go nonsense "$fresh_pi" "$fresh_cc" 'not json' - stub || { sp_teardown; return 1; }
  local over_pi over_cc over_cx reset_cc
  over_pi="$(_claude_body 85)"; over_cc="$(_claude_body 100)"; over_cx="$(_b281_codex 98 62)"
  _b281_go over-threshold "$over_pi" "$over_cc" "$over_cx" - stub || { sp_teardown; return 1; }
  reset_cc='{"five_hour": {"utilization": 100, "resets_at": "2001-01-01T00:00:00Z"}, "seven_day": {"utilization": 41, "resets_at": "2099-09-19T19:00:00Z"}, "limits": []}'
  _b281_go back-after-reset "$fresh_pi" "$reset_cc" "$fresh_cx" - stub || { sp_teardown; return 1; }
  rm -f "$SP_FX/gateway/pools-applied.json"
  _b281_go pools-not-applied "$fresh_pi" "$reset_cc" "$fresh_cx" - stub || { sp_teardown; return 1; }
  printf '{"applied": true}\n' > "$SP_FX/gateway/pools-applied.json"
  _b281_row 1 40; _b281_row 3 40
  _b281_go pools-applied "$fresh_pi" "$fresh_cc" "$fresh_cx" - stub || { sp_teardown; return 1; }
  _b281_row 1 100; _b281_row 3 100
  _b281_go account-in-two-pools-full "$fresh_pi" "$fresh_cc" "$fresh_cx" - stub || { sp_teardown; return 1; }
  echo "note: state-by-state parity took $((SECONDS - t0))s" >&2
  sp_teardown
  [ -z "$_B281_BAD" ] || { echo "cases that differ from origin/main:$_B281_BAD" >&2; return 1; }
}
