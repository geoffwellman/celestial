# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/inbox.sh"   # cmd_inbox: what the steward left in the mailbox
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
