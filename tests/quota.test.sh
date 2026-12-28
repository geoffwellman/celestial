# shellcheck shell=bash
# SUBSCRIPTIONS - the two signed-in accounts the fleet actually runs on.
#
# `cel quota` knew API balances only, so the box could be one delegation away
# from a five-hour wall and nothing on the plane could see it. Everything here
# drives the real functions against a stub HTTP server and fixture credential
# files under a temporary HOME: a test that read the live credentials would
# both leak them into an assertion message and spend the owner's windows.
source "$CEL_ROOT/lib/common.sh"
# The fixture box and the provider stub live in tests/lib/quota-stub.sh (shared with steward.test.sh).
source "$CEL_ROOT/tests/lib/quota-stub.sh"
source "$CEL_ROOT/tests/lib/gateway-helpers.sh"

test_subscription_list_finds_both_providers_and_prints_no_token() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  assert_contains "$out" claude
  assert_contains "$out" codex
  assert_contains "$out" "$CX_ACCOUNT"
  case "$out" in *"$PI_TOKEN"*|*"$CC_TOKEN"*|*"$CX_TOKEN"*)
    printf 'subscription_list printed a token:\n%s\n' "$out" >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

# --- an account is WHERE it is signed in ------------------------------------
#
# Tokens are refreshed at will, so an identity derived from one would mint a
# new account, cache file and row on every refresh. The identity is the
# credential's HOME - pi, claude-code, the codex account id - so a refresh
# overwrites one file and the row count is the login count.
test_a_rotated_pi_token_leaves_one_row_and_one_cache_file() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  # the five stale files this box woke up with, as one of them
  mkdir -p "$CEL_CACHE"
  printf '%s' '{"provider":"claude","account":"abc123","windows":[],"extra":{}}' \
    > "$CEL_CACHE/subscription-claude-abc123.json"

  subscription_list >/dev/null
  # pi refreshes its OAuth token between the two reads, as it does all day
  jq -nc --arg t "${PI_TOKEN}-rotated" '{anthropic: {access: $t, refresh: "r"}}' \
    > "$HOME/.pi/agent/auth.json"
  rm -f "$(_sub_cache_file claude pi)"
  local out; out="$(subscription_list)"

  # pi and Claude Code are two credential files and so two cache files; what
  # must NOT be there is a third one minted by the refresh.
  assert_eq "$(ls "$CEL_CACHE" | grep -c '^subscription-claude-')" 2
  [ -f "$(_sub_cache_file claude pi)" ] || {
    printf 'the cache is not keyed by identity: %s\n' "$(ls "$CEL_CACHE")" >&2; return 1; }
  [ -f "$CEL_CACHE/subscription-claude-abc123.json" ] && {
    printf 'the stale token-hashed cache file survived\n' >&2; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude")] | length')" 1
  _quota_stub_stop
  _quota_teardown
}

# pi and Claude Code hold two copies of one subscription. Same windows, one
# row - two rows double every number on the display and halve nobody's trust
# in it. Different windows are two subscriptions, and stay two rows.
test_pi_and_claude_code_fold_into_one_row_when_the_windows_match() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude")] | length')" 1
  assert_eq "$(printf '%s' "$out" | jq -r '.[] | select(.provider == "claude") | .label')" 'pi + claude-code'
  _quota_stub_stop
  _quota_teardown
}

test_two_claude_logins_with_different_windows_stay_two_rows() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)" "$(_claude_body 71.0 22.0)"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude")] | length')" 2
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude") | .account] | sort | join(",")')" 'claude-code,pi'
  _quota_stub_stop
  _quota_teardown
}

# AN UNREADABLE ACCOUNT IS A ROW, NOT A SILENCE. Without the row, `cel fleet`
# lists nothing for the account while the dashboard shows it.
# A row that says why is the only version of this an operator can act on.
test_codex_unreadable_is_still_a_row_with_its_reason() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  # a port nobody is listening on: the read fails the way the live one does
  export CEL_SUB_CODEX_URL="http://127.0.0.1:1/backend-api/wham/usage"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  local row; row="$(printf '%s' "$out" | jq -c '.[] | select(.provider == "codex")')"
  assert_eq "$(printf '%s' "$row" | jq -r '.extra.state')" unreadable
  assert_eq "$(printf '%s' "$row" | jq -r '.windows | length')" 0
  [ -n "$(printf '%s' "$row" | jq -r '.extra.reason')" ] || {
    printf 'an unreadable row with no reason is a row nobody can act on\n' >&2; return 1; }
  [ -f "$(_sub_cache_file codex "$CX_ACCOUNT")" ] || {
    printf 'the unreadable row was not cached, so the fleet path cannot see it\n' >&2; return 1; }
  assert_contains "$(cmd_quota --refresh 2>/dev/null)" 'unreadable'
  _quota_stub_stop
  _quota_teardown
}

test_subscription_usage_parses_the_claude_shape() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_usage claude "$PI_TOKEN" pi)"
  assert_eq "$(printf '%s' "$out" | jq -r '.provider')" claude
  assert_eq "$(printf '%s' "$out" | jq -r '.windows[] | select(.name == "5h") | .used_pct == 16')" true
  assert_eq "$(printf '%s' "$out" | jq -r '.windows[] | select(.name == "7d") | .used_pct == 41')" true
  assert_eq "$(printf '%s' "$out" | jq -r '.extra.state')" disabled
  # `disabled_reason: out_of_credits` with spending switched off means
  # top-up is off, not "this account is spent", and the row says the true one.
  assert_eq "$(printf '%s' "$out" | jq -r '.extra.reason')" 'top-up is off'
  # the endpoint only answers an OAuth token with its beta header
  assert_contains "$(cat "$T/headers")" 'oauth-2025-04-20'
  _quota_stub_stop
  _quota_teardown
}

test_subscription_usage_parses_the_codex_shape() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_usage codex "$CX_TOKEN" "$CX_ACCOUNT")"
  assert_eq "$(printf '%s' "$out" | jq -r '.account')" "$CX_ACCOUNT"
  assert_eq "$(printf '%s' "$out" | jq -r '.windows[] | select(.name == "5h") | .used_pct == 9')" true
  assert_eq "$(printf '%s' "$out" | jq -r '.windows[] | select(.name == "7d") | .used_pct == 62')" true
  # the account header is what routes the read to the right ChatGPT account
  assert_contains "$(cat "$T/headers")" "$CX_ACCOUNT"
  _quota_stub_stop
  _quota_teardown
}

test_subscription_usage_caches_so_two_calls_ask_once() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  subscription_usage claude "$PI_TOKEN" pi >/dev/null
  subscription_usage claude "$PI_TOKEN" pi >/dev/null
  assert_eq "$(grep -c . "$T/hits")" 1
  assert_eq "$(ls "$CEL_CACHE" | grep -c '^subscription-claude-')" 1
  [ -f "$(_sub_cache_file claude pi)" ] || { printf 'pi cache file missing\n' >&2; return 1; }
  _quota_stub_stop
  _quota_teardown
}

# --- a window whose reset has passed (AH-261116) ----------------------------
# The steward said "claude 5h: 97% now, ~97% at reset 2026-11-16T02:09:59Z"
# four hours after that reset. Anthropic spells a reset
# `2026-11-16T02:09:59.995970+00:00`; the past-reset check stripped the
# fraction and gave jq's fromdateiso8601 an offset it cannot read, so every
# such reading was "no reset known" - never past, and never projected either.
# A window whose reset has passed has NO NUMBER: the reading describes a
# window that is over. Every surface reads it through one rule.
_reset_iso() { # <seconds-from-now> -> the provider's own spelling
  date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%S.995970+00:00
}

test_a_window_whose_reset_passed_reads_as_reset_with_no_number() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  # the reset is half a minute past a whole minute, so the expected "in 2h 0m",
  # worked out a moment later, cannot cross a minute (it read "1h 59m" once in CI)
  local f n; f="$(_sub_cache_file claude pi)"; n="$(_reset_iso 7230)"; mkdir -p "$CEL_CACHE"
  jq -nc --arg p "$(_reset_iso -3600)" --arg q "$(_reset_iso -60)" --arg n "$n" \
    '{provider: "claude", account: "pi", label: "pi", source: "direct",
      windows: [{name: "5h", scope: null, used_pct: 97, resets_at: $p},
                {name: "7d", scope: null, used_pct: 96, resets_at: $q},
                {name: "7d", scope: "Fable", used_pct: 40, resets_at: $n}],
      extra: {state: "enabled", reason: ""}}' > "$f"
  # inside the cache's sixty seconds nothing is read, and still no old number
  local row; row="$(subscription_usage claude "$PI_TOKEN" pi)"
  assert_eq "$(printf '%s' "$row" | jq -c '[.windows[] | [.name, (.reset // false), .used_pct]]')" \
    '[["5h",true,null],["7d",true,null],["7d",false,40]]'
  # the cached list - the steward's and `cel fleet`'s path - reads it the same
  assert_eq "$(subscription_list --cached | jq -c '[.[0].windows[] | [.name, (.reset // false), .used_pct]]')" \
    '[["5h",true,null],["7d",true,null],["7d",false,40]]'
  assert_eq "$(_sub_line "$row")" "5h reset, no fresh reading   7d reset, no fresh reading   7d Fable 40% (resets $(sub_reset_human "$n"), $(sub_left_human "$n"))   "
  _quota_teardown
}

# THE FRESH READ FAILS - the provider is down or rate-limited. The reading it
# replaces is not quoted for a window that has reset since: that window is
# still listed, as reset with no fresh reading. A window still running keeps
# its last number, said to be the last known one and when it was read: an
# account that was spent is still spent until a reading says otherwise.
test_a_failed_read_after_the_reset_says_reset_no_fresh_reading() {
  _quota_setup
  _quota_manifest_stub
  mkdir -p "$T/bin"; printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/omp"; chmod +x "$T/bin/omp"
  export PATH="$T/bin:$PATH" CEL_CPA_AUTH_DIR="$T/no-vault"
  export CEL_SUB_ANTHROPIC_URL="http://127.0.0.1:1/api/oauth/usage"
  export CEL_SUB_CODEX_URL="http://127.0.0.1:1/backend-api/codex-wham/usage"
  . "$CEL_ROOT/lib/quota.sh"
  local f m read; f="$(_sub_cache_file claude pi)"; mkdir -p "$CEL_CACHE"
  jq -nc --arg p "$(_reset_iso -3600)" --arg n "$(_reset_iso 86400)" \
    '{provider: "claude", account: "pi", label: "pi", source: "direct",
      windows: [{name: "5h", scope: null, used_pct: 97, resets_at: $p},
                {name: "7d", scope: null, used_pct: 48, resets_at: $n}],
      extra: {state: "enabled", reason: ""}}' > "$f"
  touch -d '-5 minutes' "$f"
  m="$(stat -c %Y "$f")"; read="$(date -u -d "@$m" +%Y-%m-%dT%H:%M:%SZ)"
  local row; row="$(subscription_usage claude "$PI_TOKEN" pi)"
  assert_eq "$(printf '%s' "$row" | jq -r '[.extra.state, .extra.failed.why, .extra.failed.read_at] | join(" | ")')" "enabled | no connection (curl exit 7) | $read"
  assert_eq "$(printf '%s' "$row" | jq -c '[.windows[] | [.name, (.reset // false), .used_pct, (.stale // false), .read_at]]')" \
    "[[\"5h\",true,null,false,null],[\"7d\",false,48,true,\"$read\"]]"
  # cached that way, so the next read and the fleet path see the same row -
  # and a second failed read keeps the time of the reading, not of the failure
  touch -d '-2 minutes' "$f"
  row="$(subscription_usage claude "$PI_TOKEN" pi)"
  assert_eq "$(printf '%s' "$row" | jq -c '[.windows[] | [.name, (.reset // false), .used_pct, .read_at]]')" \
    "[[\"5h\",true,null,null],[\"7d\",false,48,\"$read\"]]"
  local out; out="$(cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" '5h reset, no fresh reading'
  assert_contains "$out" "7d 48% (last known, read $(sub_reset_human "$read"); resets "
  case "$out" in *97%*) printf 'cel quota showed a reset window with its old number:\n%s\n' "$out" >&2; return 1;; esac
  _quota_teardown
}

# THE CASE THE LAST-KNOWN NUMBER IS FOR. A week spent to 100% that has not
# reset is still spent when the read fails, and a 5h window at 100% still
# vetoes the profiles routed at it - an exhausted account must not look fine
# until the next read that works.
test_a_failed_read_keeps_a_spent_window_spent_and_vetoed() {
  _quota_setup
  export CEL_SUB_ANTHROPIC_URL="http://127.0.0.1:1/api/oauth/usage"
  . "$CEL_ROOT/lib/quota.sh"
  _subscription_accounts() { printf 'claude\tpi\t%s\n' "$PI_TOKEN"; }
  local f; f="$(_sub_cache_file claude pi)"; mkdir -p "$CEL_CACHE"
  jq -nc --arg n "$(_reset_iso 7200)" --arg w "$(_reset_iso 86400)" \
    '{provider: "claude", account: "pi", label: "pi", source: "direct",
      windows: [{name: "5h", scope: null, used_pct: 100, resets_at: $n},
                {name: "7d", scope: null, used_pct: 100, resets_at: $w}],
      extra: {state: "enabled", reason: ""}}' > "$f"
  touch -d '-5 minutes' "$f"
  local row; row="$(subscription_usage claude "$PI_TOKEN" pi)"
  assert_eq "$(printf '%s' "$row" | jq -c '[.windows[] | [.name, .used_pct, .stale]]')" '[["5h",100,true],["7d",100,true]]'
  local msg=""
  quota_vetoed anthropic unknown && msg="$SUBSCRIPTION_VETO"
  [ -n "$msg" ] || { echo 'a last-known spent 5h window was not vetoed'; return 1; }
  assert_contains "$msg" 'last known'
  _quota_teardown
}

# The gateway's accounts take the same path: the incident's reading was one.
test_a_gateway_account_that_cannot_be_read_still_says_its_window_reset() {
  _quota_setup
  _cpa_vault
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  export CEL_SUB_ANTHROPIC_URL="http://127.0.0.1:1/api/oauth/usage"
  export CEL_SUB_CODEX_URL="http://127.0.0.1:1/backend-api/codex-wham/usage"
  . "$CEL_ROOT/lib/quota.sh"
  mkdir -p "$CEL_CACHE"
  jq -nc --arg p "$(_reset_iso -3600)" --arg n "$(_reset_iso 86400)" \
    '{provider: "claude", account: "ant-one", label: "one@example.invalid", source: "cliproxy",
      windows: [{name: "5h", scope: null, used_pct: 97, resets_at: $p},
                {name: "7d", scope: null, used_pct: 48, resets_at: $n}],
      extra: {state: "enabled", reason: ""}}' > "$(_sub_cache_file claude ant-one)"
  local row; row="$(subscription_list | jq -c '.[] | select(.account == "ant-one")')"
  assert_eq "$(printf '%s' "$row" | jq -r '[.extra.state, .extra.failed.why] | join(" | ")')" "enabled | no connection (curl exit 7)"
  assert_eq "$(printf '%s' "$row" | jq -c '[.windows[] | [.name, (.reset // false), .used_pct, (.stale // false)]]')" '[["5h",true,null,false],["7d",false,48,true]]'
  assert_eq "$(subscription_list --cached | jq -c '.[] | select(.account == "ant-one") | [.windows[] | [.name, (.reset // false), (.stale // false)]]')" '[["5h",true,false],["7d",false,true]]'
  _quota_teardown
}

# --- ONE EMAIL, TWO ORGANISATIONS (b256) ------------------------------------
#
# One person signed in to two organisations is two vault files with one email
# and no account uuid. Both readings were kept under that email, so the second
# read overwrote the first: a dead login passed as good, or a good one was
# refused. Each sign-in file is its own account and keeps its own reading, and
# its row says which organisation it is.
_cpa_one_email_vault() {
  export CEL_CPA_AUTH_DIR="$T/cpa-auth"
  mkdir -p "$CEL_CPA_AUTH_DIR"; chmod 700 "$CEL_CPA_AUTH_DIR"
  jq -nc '{type: "claude", access_token: "fixture-cpa-dead", refresh_token: "fixture-cpa-refresh-dead",
    expire: "2020-01-01T00:00:00Z", account: {email_address: "ana@alpha.test"}}' \
    > "$CEL_CPA_AUTH_DIR/claude-aaaa1111-ana@alpha.test.json"
  jq -nc '{type: "claude", access_token: "fixture-cpa-live", refresh_token: "fixture-cpa-refresh-live",
    expire: "2099-01-01T00:00:00Z", account: {email_address: "ana@alpha.test"}}' \
    > "$CEL_CPA_AUTH_DIR/claude-bbbb2222-ana@alpha.test.json"
  printf '%s\n' fixture-cpa-live > "$T/fresh"
  # the gateway's own refresh of the dead one was refused: that is what makes it a login
  export CEL_GATEWAY_STATE="$T/gw" CEL_CPA_GATEWAY_URL="http://127.0.0.1:$(cat "$T/port")"
  mkdir -p "$CEL_GATEWAY_STATE"; chmod 700 "$CEL_GATEWAY_STATE"
  printf 'fixture-mgmt-secret\n' > "$CEL_GATEWAY_STATE/management-key"
  chmod 600 "$CEL_GATEWAY_STATE/management-key"
  jq -nc '{files: [
    {name: "claude-aaaa1111-ana@alpha.test.json", status: "error", status_message: "invalid grant", unavailable: true},
    {name: "claude-bbbb2222-ana@alpha.test.json", status: "active", status_message: ""}]}' > "$T/auth-files.json"
}

test_two_sign_ins_for_one_email_each_keep_their_own_reading() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_one_email_vault
  . "$CEL_ROOT/lib/quota.sh"
  local out dead live human
  out="$(subscription_list)"
  # the cache is what the fleet and the steward read: it must hold a row for each sign-in, not one shared row
  assert_eq "$(subscription_list --cached | jq '[.[] | select(.provider == "claude")] | length')" 2 || return 1
  dead="$(printf '%s' "$out" | jq -c '.[] | select(.label == "ana@alpha.test (org aaaa1111)")')"
  live="$(printf '%s' "$out" | jq -c '.[] | select(.label == "ana@alpha.test (org bbbb2222)")')"
  assert_eq "$(printf '%s' "$dead" | jq -r '.extra.state')" needs_login
  assert_eq "$(printf '%s' "$dead" | jq -r '.windows | length')" 0
  assert_eq "$(printf '%s' "$live" | jq -r '.extra.state')" enabled
  assert_eq "$(printf '%s' "$live" | jq -r '.windows[] | select(.name == "5h") | .used_pct')" 16
  # the cache says the same to the fleet and the steward, which read it without asking anyone
  assert_eq "$(subscription_list --cached | jq -r '[.[] | select(.provider == "claude") | .label] | sort | join(",")')" \
    'ana@alpha.test (org aaaa1111),ana@alpha.test (org bbbb2222)'
  # one file per sign-in, named by a hash: no email and no organisation in the name
  assert_eq "$(ls "$CEL_CACHE" | grep -c '^subscription-claude-')" 2
  assert_eq "$(ls "$CEL_CACHE" | grep -c '@')" 0
  # the human answer draws each row with its own organisation
  human="$(cmd_quota --refresh 2>/dev/null)"
  assert_contains "$human" '(org aaaa1111)'
  assert_contains "$human" '(org bbbb2222)'
  unset CEL_CPA_GATEWAY_URL CEL_GATEWAY_STATE
  _quota_stub_stop
  _quota_teardown
}

# THE OLD SHARED READING IS NOT ANYONE'S (b256). Before a sign-in's file was part of its
# name, two sign-ins with one email wrote one reading, and that reading is carried to
# neither. A sign-in alone with its email keeps its reading under the new name, read
# time and all: it is the same login, so the reading it had is its own.
_cpa_legacy_name() { # <email> -> where a claude sign-in with that email (and no uuid) was kept before
  printf '%s/subscription-claude-%s.json' "$CEL_CACHE" "$(printf 'claude\t%s' "$1" | sha256sum | cut -c1-16)"
}

test_an_old_shared_reading_is_carried_for_one_account_and_used_for_neither_of_two() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  export CEL_CPA_AUTH_DIR="$T/cpa-auth"
  mkdir -p "$CEL_CPA_AUTH_DIR"; chmod 700 "$CEL_CPA_AUTH_DIR"
  jq -nc '{type: "claude", access_token: "fixture-cpa-solo", expire: "2099-01-01T00:00:00Z",
    account: {email_address: "solo@alpha.test"}}' > "$CEL_CPA_AUTH_DIR/claude-cccc3333-solo@alpha.test.json"
  jq -nc '{type: "claude", access_token: "fixture-cpa-dup-dead", expire: "2020-01-01T00:00:00Z",
    account: {email_address: "dup@alpha.test"}}' > "$CEL_CPA_AUTH_DIR/claude-dddd4444-dup@alpha.test.json"
  jq -nc '{type: "claude", access_token: "fixture-cpa-dup-live", expire: "2099-01-01T00:00:00Z",
    account: {email_address: "dup@alpha.test"}}' > "$CEL_CPA_AUTH_DIR/claude-eeee5555-dup@alpha.test.json"
  printf '%s\n' fixture-cpa-solo fixture-cpa-dup-live > "$T/fresh"
  . "$CEL_ROOT/lib/quota.sh"
  mkdir -p "$CEL_CACHE"
  local r solo_new was cached out
  r="$(_reset_iso 3600)"
  solo_new="$(_sub_cache_file claude solo@alpha.test claude-cccc3333-solo@alpha.test.json)"
  jq -nc --arg r "$r" '{provider: "claude", account: "solo@alpha.test", label: "solo@alpha.test", source: "cliproxy",
    windows: [{name: "5h", scope: null, used_pct: 77, resets_at: $r}], extra: {state: "enabled", reason: ""}}' \
    > "$(_cpa_legacy_name solo@alpha.test)"
  jq -nc --arg r "$r" '{provider: "claude", account: "dup@alpha.test", label: "dup@alpha.test", source: "cliproxy",
    windows: [{name: "5h", scope: null, used_pct: 99, resets_at: $r}], extra: {state: "enabled", reason: ""}}' \
    > "$(_cpa_legacy_name dup@alpha.test)"
  touch -d "@$(( $(date +%s) - 3600 ))" "$(_cpa_legacy_name solo@alpha.test)"
  was="$(stat -c %Y "$(_cpa_legacy_name solo@alpha.test)")"
  cached="$(subscription_list --cached)"
  # the single account keeps its 77% under its new name, with the time it was read
  assert_eq "$(printf '%s' "$cached" | jq -r '.[] | select(.label == "solo@alpha.test") | .windows[0].used_pct')" 77
  [ ! -e "$(_cpa_legacy_name solo@alpha.test)" ] || { printf 'a single account kept its old name\n' >&2; return 1; }
  assert_eq "$(stat -c %Y "$solo_new")" "$was"
  # the shared one is used for neither: no row from it, and its name is gone
  [ ! -e "$(_cpa_legacy_name dup@alpha.test)" ] || { printf 'the shared old reading survived\n' >&2; return 1; }
  assert_eq "$(printf '%s' "$cached" | jq -r '[.[] | select((.label // "") | startswith("dup@"))] | length')" 0
  # the next read asks each of them afresh: the dead one is not called live, the live one reads its own windows
  out="$(subscription_list)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select((.label // "") | startswith("dup@")) | .extra.state] | sort | join(",")')" 'enabled,stale'
  assert_eq "$(printf '%s' "$out" | jq -r '[.. | numbers | select(. == 99)] | length')" 0
  _quota_stub_stop
  _quota_teardown
}

# THE SETTLING LOOKS AT THE SIGN-IN FILES THEMSELVES, TWICE (b281). It is done once a box and removes readings, so a listing kept
# from before must not stand in for either look, and a look that was cut short settles nothing.
test_the_settling_of_old_names_looks_at_the_files_twice_and_never_on_half_a_look() {
  _quota_setup
  export CEL_CPA_AUTH_DIR="$T/cpa-auth"
  mkdir -p "$CEL_CPA_AUTH_DIR" "$CEL_CACHE"; chmod 700 "$CEL_CPA_AUTH_DIR"
  jq -nc '{type: "claude", access_token: "fixture", account: {email_address: "solo@alpha.test"}}' > "$CEL_CPA_AUTH_DIR/claude-cccc3333-solo@alpha.test.json"
  . "$CEL_ROOT/lib/quota.sh"
  eval "$(declare -f _cpa_accounts_read | sed '1s/_cpa_accounts_read/_real_accounts_read/')"
  _cpa_accounts >/dev/null # a listing is kept
  _cpa_accounts_read() { _real_accounts_read; return 3; }
  _sub_migrate_vault
  [ ! -e "$CEL_CACHE/.sign-in-names" ] || { echo "half a look settled the names" >&2; return 1; }
  _cpa_accounts_read() { echo look >> "$T/looks"; _real_accounts_read; }
  _sub_migrate_vault
  assert_eq "$(grep -c . "$T/looks")" 2 || return 1
  [ -e "$CEL_CACHE/.sign-in-names" ] || { echo "two whole looks did not settle the names" >&2; return 1; }
  _quota_teardown
}

# OMP'S OWN READING KEEPS ITS NAME (b256). omp's login for an account is kept under the provider and
# account alone, the name a vault sign-in had before. Settling the old names must not take it for one,
# the first time or on any later call, nor drop the saved reading with it.
test_an_omp_reading_under_an_old_name_is_never_moved_or_dropped() {
  _quota_setup
  export CEL_CPA_AUTH_DIR="$T/cpa-auth"
  mkdir -p "$CEL_CPA_AUTH_DIR" "$CEL_CACHE"; chmod 700 "$CEL_CPA_AUTH_DIR"
  local who old before
  for who in solo dup; do
    jq -nc --arg e "$who@alpha.test" '{type: "claude", access_token: "fixture-cpa", expire: "2099-01-01T00:00:00Z", account: {email_address: $e}}' \
      > "$CEL_CPA_AUTH_DIR/claude-cccc3333-$who@alpha.test.json"
  done
  cp "$CEL_CPA_AUTH_DIR/claude-cccc3333-dup@alpha.test.json" "$CEL_CPA_AUTH_DIR/claude-dddd4444-dup@alpha.test.json"
  . "$CEL_ROOT/lib/quota.sh"
  for who in solo dup; do
    jq -nc --arg e "$who@alpha.test" --arg r "$(_reset_iso 3600)" '{provider: "claude", account: $e, label: $e, source: "omp",
      windows: [{name: "5h", scope: null, used_pct: 12, resets_at: $r}], extra: {state: "enabled", reason: ""}}' > "$(_cpa_legacy_name "$who@alpha.test")"
  done
  printf '{}' > "$(_quota_reading_file)"
  before="$(cd "$CEL_CACHE" && stat -c '%n %i' subscription-*.json quota-reading.json)"
  subscription_list --cached >/dev/null
  assert_eq "$(cd "$CEL_CACHE" && stat -c '%n %i' subscription-*.json quota-reading.json)" "$before" || return 1
  # and once settled, a file with an old name is nobody's to settle again: the vault is not even listed for it
  old="$(_cpa_legacy_name solo@alpha.test)"
  jq '.source = "cliproxy"' "$old" > "$T/r" && cat "$T/r" > "$old"
  assert_eq "$(_cpa_accounts() { echo listed >&2; }; _cpa_accounts_read() { echo listed >&2; }; _sub_migrate_vault 2>&1)" "" || return 1
  assert_eq "$(cd "$CEL_CACHE" && stat -c '%n %i' subscription-*.json quota-reading.json)" "$before" || return 1
  _quota_teardown
}

# A SIGN-IN FILE THAT CANNOT BE READ SETTLES NOTHING (b256). Empty or cut short, it has no email, so the other
# sign-in of that email looks like the only one. The shared reading must not go to it, then or later.
test_an_old_reading_waits_until_every_sign_in_file_can_be_read() {
  _quota_setup
  export CEL_CPA_AUTH_DIR="$T/cpa-auth"
  mkdir -p "$CEL_CPA_AUTH_DIR" "$CEL_CACHE"; chmod 700 "$CEL_CPA_AUTH_DIR"
  local one="$CEL_CPA_AUTH_DIR/claude-dddd4444-dup@alpha.test.json" two="$CEL_CPA_AUTH_DIR/claude-eeee5555-dup@alpha.test.json" old part
  jq -nc '{type: "claude", access_token: "fixture-cpa", expire: "2099-01-01T00:00:00Z", account: {email_address: "dup@alpha.test"}}' > "$one"
  . "$CEL_ROOT/lib/quota.sh"
  old="$(_cpa_legacy_name dup@alpha.test)"
  jq -nc --arg r "$(_reset_iso 3600)" '{provider: "claude", account: "dup@alpha.test", label: "dup@alpha.test", source: "cliproxy",
    windows: [{name: "5h", scope: null, used_pct: 99, resets_at: $r}], extra: {state: "enabled", reason: ""}}' > "$old"
  for part in '' '{"type": "claude", "acc'; do
    printf '%s' "$part" > "$two"
    subscription_list --cached >/dev/null
    [ -e "$old" ] && [ ! -e "$CEL_CACHE/.sign-in-names" ] || { echo "settled with a sign-in file of: '$part'"; ls -A "$CEL_CACHE"; return 1; }
  done
  # whole again, both are seen, and the reading is neither's
  cp "$one" "$two"
  assert_eq "$(subscription_list --cached | jq 'length')" 0 || return 1
  [ ! -e "$old" ] && [ -e "$CEL_CACHE/.sign-in-names" ] || { echo 'not settled once the files are whole'; return 1; }
  assert_eq "$(ls "$CEL_CACHE" | grep -c '^subscription-')" 0
  _quota_teardown
}

# TWO SIGN-INS NEVER SHOW ONE LABEL (b256). The organisation is read only where the file's name has its hash, right
# before the email: an email may itself start with letters that look like one, and a plan may have dashes. Names that
# say the same are told apart by the file.
test_every_sign_in_of_a_shared_email_has_a_label_of_its_own() {
  _quota_setup
  export CEL_CPA_AUTH_DIR="$T/cpa-auth"
  mkdir -p "$CEL_CPA_AUTH_DIR"
  local f e
  while read -r f e; do
    jq -nc --arg t "${f%%-*}" --arg e "$e" '{type: $t, email: $e}' > "$CEL_CPA_AUTH_DIR/$f"
  done <<'EOF'
claude-abcdef-foo@x.test.json abcdef-foo@x.test
claude-cccc3333-abcdef-foo@x.test.json abcdef-foo@x.test
claude-dddd4444-solo@x.test.json solo@x.test
codex-Ana@my-co.test-plus.json ana@my-co.test
codex-bbbb2222-ana@my-co.test-self-serve-team.json ana@my-co.test
codex-eeee5555-twin@x.test-team.json twin@x.test
codex-old-eeee5555-twin@x.test-team.json twin@x.test
EOF
  # a second name for one sign-in's file: everything the label reads from it is the same
  mv "$CEL_CPA_AUTH_DIR/codex-old-eeee5555-twin@x.test-team.json" "$CEL_CPA_AUTH_DIR/copy-eeee5555-twin@x.test-team.json"
  jq '.type = "codex"' "$CEL_CPA_AUTH_DIR/codex-eeee5555-twin@x.test-team.json" > "$CEL_CPA_AUTH_DIR/copy-eeee5555-twin@x.test-team.json"
  . "$CEL_ROOT/lib/quota.sh"
  assert_eq "$(_cpa_labels | cut -f3)" "abcdef-foo@x.test (no org)
abcdef-foo@x.test (org cccc3333)
solo@x.test
ana@my-co.test (no org, plus)
ana@my-co.test (org bbbb2222, self-serve-team)
twin@x.test (org eeee5555, team, file codex-eeee5555-twin@x.test-team.json)
twin@x.test (org eeee5555, team, file copy-eeee5555-twin@x.test-team.json)" || return 1
  assert_eq "$(_cpa_labels | cut -f1,2,4)" "$(_cpa_accounts | cut -f1,2,4)" || return 1
  # in the narrow column the plan goes before the organisation does
  assert_eq "$(_quota_label_fit 'ana@my-co.test (org bbbb2222, self-serve-team)' 24)" 'ana@my-co (org bbbb2222)' || return 1
  assert_eq "$(_quota_label_fit 'a.long.address@my-co.test (no org, plus)' 24)" 'a.long.ad (no org, plus)'
  _quota_teardown
}

# OMP KNOWS AN ACCOUNT BY ITS EMAIL ALONE (b256), so with two sign-ins of one email it cannot say which it read. Its row
# gives way when the gateway read either of them, and so does its word that the login is lost; read by neither, omp's
# own reading stands beside both.
test_omps_row_for_a_shared_email_gives_way_to_either_sign_in() {
  _quota_setup
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  _cpa_accounts() { printf 'claude\tone@example.invalid\tone@example.invalid\tclaude-%s-one@example.invalid.json\n' aaaa1111 bbbb2222; }
  _sub_opencode_rows() { :; }
  _sub_cliproxy_rows() {
    printf 'claude-aaaa1111-one@example.invalid.json\x1f'; _cpa_unreadable_row claude one@example.invalid 'one@example.invalid (org aaaa1111)'
    printf 'claude-bbbb2222-one@example.invalid.json\x1f'
    _cpa_unreadable_row claude one@example.invalid 'one@example.invalid (org bbbb2222)' | jq -c --argjson w "$READ" '.windows = $w'
  }
  _rows() { subscription_list 2>/dev/null | jq -r '[.[] | select(.provider == "claude" and (.label | startswith("one@"))) | .source + ":" + .label] | sort | join("\n")'; }
  local both=$'cliproxy:one@example.invalid (org aaaa1111)\ncliproxy:one@example.invalid (org bbbb2222)'
  READ='[]'; assert_eq "$(_rows)" "$both"$'\nomp:one@example.invalid' || return 1
  READ="$(jq -nc --arg r "$(_reset_iso 3600)" '[{name: "5h", scope: null, used_pct: 7, resets_at: $r}]')"
  assert_eq "$(_rows)" "$both" || return 1
  assert_eq "$(ls "$CEL_CACHE" | grep -c "^$(basename "$(_sub_cache_file claude one@example.invalid claude-bbbb2222-one@example.invalid.json)")\$")" 1 || return 1
  # omp's own copy has lost its login: that says nothing of the gateway's two
  jq '.reports |= map(select((.email // .metadata.email) != "one@example.invalid" or .provider != "anthropic"))
    | .disabledCredentials = [{id: 10, provider: "anthropic", type: "oauth", email: "one@example.invalid", accountId: "ant-one"}]' "$(fixture omp-usage.json)" > "$T/omp-usage.json"
  READ='[]'; assert_eq "$(_rows)" "$both"
  _quota_teardown
}

# THE NAME IS A HASH OF THE SIGN-IN, NEVER THE SIGN-IN (b256). Whatever the email, organisation or
# file name, a vault account's cache name is `subscription-<provider>-<16 hex>.json`: it carries no
# address and no organisation, and no character from a file name that a shell or a listing would
# have to quote.
test_a_sign_in_cache_name_is_a_hash_that_carries_no_address_and_no_odd_character() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local f g
  f="$(basename "$(_sub_cache_file claude "ana@alpha.test" "claude-aaaa1111-ana@alpha.test.json")")"
  g="$(basename "$(_sub_cache_file claude "a b'c\"d\$e" "x y'z\"\$ (org).json")")"
  assert_eq "$(printf '%s\n' "$f" | grep -cE '^subscription-claude-[0-9a-f]{16}\.json$')" 1 || return 1
  assert_eq "$(printf '%s\n' "$g" | grep -cE '^subscription-claude-[0-9a-f]{16}\.json$')" 1 || return 1
  _quota_teardown
}

# THE HUMAN ANSWER KEEPS THE ORGANISATION OF A LONG SHARED EMAIL (b256). A row's label is cut to
# its column, and the organisation tag is what tells two rows of one email apart: the email gives
# way first, so the tag is still on the row.
test_the_human_reading_keeps_the_organisation_tag_of_a_long_shared_email() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local reading human
  reading="$(jq -nc --argjson at "$(date +%s)" --arg r "$(_reset_iso 3600)" '{at: $at, failed: null, pool_view: null,
    doc: {balances: [], gateway: [], orch_pool: null, subscriptions: [
      {provider: "claude", label: "a.long.shared.address@alpha.test (org aaaa1111)", account: "x1", source: "cliproxy",
       windows: [{name: "5h", used_pct: 16, resets_at: $r}], extra: {state: "enabled", reason: ""}},
      {provider: "claude", label: "a.long.shared.address@alpha.test (org bbbb2222)", account: "x2", source: "cliproxy",
       windows: [], extra: {state: "needs_login", reason: "needs login: cel gateway login claude"}}]}}')"
  human="$(_quota_human "$reading" "")"
  assert_contains "$human" '(org aaaa1111)' || return 1
  assert_contains "$human" '(org bbbb2222)'
  _quota_teardown
}

# The projection reads the same spelling: 85% with an hour of five left is on
# pace for ~106% - and was reported as 85%, "no reset known", not at risk.
test_quota_at_risk_reads_the_providers_reset_spelling() {
  . "$CEL_ROOT/lib/quota.sh"
  local subs
  subs="$(jq -nc --arg r "$(_reset_iso 3600)" \
    '[{provider: "claude", label: "ana", windows: [{name: "5h", used_pct: 85, resets_at: $r}]}]')"
  assert_eq "$(printf '%s' "$subs" | quota_at_risk | jq -c '[.[] | .projected_pct >= 100]')" '[true]'
  subs="$(jq -nc --arg r "$(_reset_iso -3600)" \
    '[{provider: "claude", label: "ana", windows: [{name: "5h", used_pct: 97, resets_at: $r},
                                                   {name: "7d", used_pct: 99, resets_at: $r}]}]')"
  assert_eq "$(printf '%s' "$subs" | quota_at_risk | jq length)" 0
}

# The cached answer carries no token, but it does say when each account is
# spent - which is precisely what you would want to know before deciding a box
# was worth attacking. A normal umask leaves a new file world-readable, so the
# mode is set rather than inherited, and asserted rather than assumed.
test_subscription_cache_is_readable_only_by_its_owner() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  # a permissive umask is the case this exists for
  ( umask 022
    subscription_usage claude "$PI_TOKEN" pi >/dev/null )
  local f; f="$(ls "$CEL_CACHE"/subscription-claude-*.json | head -n1)"
  assert_eq "$(stat -c %a "$f")" 600
  assert_eq "$(stat -c %a "$CEL_CACHE")" 700
  _quota_stub_stop
  _quota_teardown
}

test_quota_vetoed_refuses_a_full_five_hour_window_with_its_reset() {
  _quota_setup
  _quota_stub_server "$(_claude_body 100.0 99.0)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local msg=""
  quota_vetoed anthropic unknown && msg="$SUBSCRIPTION_VETO"
  [ -n "$msg" ] || { echo 'anthropic at 100% was not vetoed'; return 1; }
  assert_contains "$msg" 'resets'
  _quota_stub_stop
  _quota_teardown
}

test_quota_vetoed_lets_ninety_nine_percent_through() {
  _quota_setup
  _quota_stub_server "$(_claude_body 99.0 99.0)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  assert_fails quota_vetoed anthropic unknown
  _quota_stub_stop
  _quota_teardown
}

test_cmd_quota_prints_subscriptions_above_the_balances_without_a_token() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" SUBSCRIPTION
  assert_contains "$out" 'claude'
  assert_contains "$out" '5h 16%'
  assert_contains "$out" '7d 41%'
  case "$out" in *"$PI_TOKEN"*|*"$CX_TOKEN"*)
    printf 'cel quota printed a token\n' >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

test_cmd_quota_json_carries_subscriptions() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(cmd_quota --refresh --json 2>/dev/null)"
  assert_eq "$(printf '%s' "$out" | jq -r '.subscriptions | length >= 2')" true
  assert_eq "$(printf '%s' "$out" | jq -r '[.subscriptions[].provider] | sort | unique | join(",")')" 'claude,codex'
  _quota_stub_stop
  _quota_teardown
}

# The fleet path never asks a provider: it reads the cache and folds exactly
# as the live path does, or `cel fleet` and `cel quota` disagree about how
# many subscriptions this box has - which is the bug this ticket exists for.
test_the_cached_list_is_the_same_list_as_the_live_one() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local live cached
  live="$(subscription_list | jq -S .)"
  cached="$(subscription_list --cached | jq -S .)"
  assert_eq "$cached" "$live"
  _quota_stub_stop
  _quota_teardown
}

# --- ask the box what it already knows ---------------------------------------
#
# `omp usage --json` holds refreshed OAuth per account and answers for all of
# them, with `.limits[]` as the authoritative window list; a stale per-file
# token is a worse source than the box already has.
#
# NOTHING HERE CALLS A PROVIDER. `omp` is a stub on a prepended PATH printing
# canned JSON, exactly as the endpoint stub above serves the fallback path.

# THE FIXTURE IS A REAL ANSWER, with the identities replaced by fictional
# ones: `omp usage --json | jq del(.reports[].limits)` carries no secret, and
# a stub shaped like a document omp does not produce tests nothing. So
# tests/fixtures/omp-usage.json is the real shape:
# {generatedAt, reports:[{provider, metadata:{accountId,email,planType},
# limits:[...]}], accountsWithoutUsage, disabledCredentials, capacity}, with
# three Anthropic accounts (each carrying a Fable-scoped weekly window), two
# ChatGPT accounts and opencode-go - plus one `null` limit added to the first
# Anthropic report, because a window that answers null must be skipped rather
# than drawn at 0%. Its `resetsAt` values are moved ahead by one offset (order
# kept): a reset already past reads as reset with no number.
_omp_stub() {
  mkdir -p "$T/bin"
  cp "$(fixture omp-usage.json)" "$T/omp-usage.json"
  cat >"$T/bin/omp" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  usage) cat "$OMP_USAGE_JSON" ;;
  auth-gateway) case "$2" in status) printf '%s\n' '{"ready":false}' ;; esac ;;
esac
EOF
  chmod +x "$T/bin/omp"
  export OMP_USAGE_JSON="$T/omp-usage.json"
  export PATH="$T/bin:$PATH"
}

test_omp_usage_is_the_source_and_every_account_is_its_own_row() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude")] | length')" 3
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "codex")] | length')" 2
  # an account is provider + account id, and a reader tells them apart by email
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude") | .label] | sort | join(",")')" \
    'one@example.invalid,three@example.invalid,two@example.invalid'
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude") | .account] | sort | join(",")')" \
    'ant-one,ant-three,ant-two'
  case "$out" in *"$PI_TOKEN"*|*"$CX_TOKEN"*)
    printf 'the omp path printed a token\n' >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

# Fable is not a special case - it is one scoped window among several, and
# hardcoding its name would reintroduce this bug for the next one.
test_a_scoped_window_keeps_its_scope_and_is_not_dropped() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  local row; row="$(subscription_list | jq -c '.[] | select(.account == "ant-one")')"
  assert_eq "$(printf '%s' "$row" | jq -r '[.windows[] | select(.scope == "Fable")] | length')" 1
  assert_eq "$(printf '%s' "$row" | jq -r '.windows[] | select(.scope == "Fable") | .used_pct')" 31
  # and it is told apart from the account-wide window of the same length
  assert_eq "$(printf '%s' "$row" | jq -r '[.windows[] | select(.name == "7d")] | length')" 2
  assert_contains "$(cmd_quota --refresh 2>/dev/null)" 'Fable'
}

test_a_null_window_is_skipped_rather_than_drawn_empty() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  local row; row="$(subscription_list | jq -c '.[] | select(.account == "ant-one")')"
  assert_eq "$(printf '%s' "$row" | jq -r '.windows | length')" 3
  assert_eq "$(printf '%s' "$row" | jq -r '[.windows[] | select(.used_pct == null)] | length')" 0
}

# This repo runs on boxes with no omp at all, and absent it must degrade to
# exactly today's behaviour rather than to an error.
test_without_omp_the_endpoint_reads_answer_exactly_as_before() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  mkdir -p "$T/empty"
  export PATH="$T/empty:/usr/bin:/bin"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" '5h 16%'
  assert_contains "$out" '7d 41%'
  assert_contains "$out" 'codex'
  _quota_stub_stop
  _quota_teardown
}

# A plan with windows and no credit number is normal, not a gap to fill with
# `unknown`: opencode renders usage and no balance row at all.
test_opencode_renders_usage_and_no_credit_row() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  assert_eq "$(subscription_list | jq -r '[.[] | select(.provider == "opencode")] | length')" 1
  # a plan with three windows and no credit number at all
  assert_eq "$(subscription_list | jq -r '.[] | select(.provider == "opencode") | .windows | length')" 3
  local out; out="$(cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" 'opencode'
  # the balances table names providers that declare a balance; opencode has none
  assert_eq "$(printf '%s' "$out" | sed -n '/PROVIDER/,$p' | grep -c opencode)" 0
}

# "Out of credits" on a healthy account is worse than silence: the field is
# `extra_usage.disabled_reason` with `spend.enabled=false`, which means top-up
# is switched off.
# The field lives in the Anthropic OAuth usage response, which is the direct
# path - omp's document does not carry it - so this drives that path with no
# omp on PATH, exactly as a box without the broker runs.
test_top_up_being_off_never_reads_as_out_of_credits() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(cmd_quota --refresh 2>/dev/null)"
  case "$out" in *'out of credits'*|*'out_of_credits'*)
    printf 'a healthy account was reported as out of credits:\n%s\n' "$out" >&2; return 1;; esac
  assert_contains "$out" 'top-up is off'
}

# CREDIT IS WORKSPACE-SCOPED, DECIDED. A workspace without the key reads
# `unknown`, and that is a fact about where you are standing - not a fault.
# The fault is asking and not being able to tell, and the two must not read
# the same.
_quota_manifest_stub() {
  CEL_MANIFEST="$T/agents.yaml"
  export CEL_MANIFEST
  cat >"$CEL_MANIFEST" <<'YAML'
providers:
  nokeyhere:
    key_env: CEL_TEST_ABSENT_KEY
    balance: {url: "http://127.0.0.1:1/balance", jq: ".credit", unit: usd, floor: 1}
  deadend:
    key_env: CEL_TEST_PRESENT_KEY
    balance: {url: "http://127.0.0.1:1/balance", jq: ".credit", unit: usd, floor: 1}
YAML
  unset CEL_TEST_ABSENT_KEY
  export CEL_TEST_PRESENT_KEY=fixture-not-a-real-key
  export CEL_QUOTA_DIR="$T/quota"
}

test_no_key_in_this_workspace_reads_differently_from_asked_and_failed() {
  _quota_setup
  _quota_manifest_stub
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" 'no key in this workspace'
  assert_contains "$out" 'could not tell'
  local js; js="$(cmd_quota --refresh --json 2>/dev/null)"
  assert_eq "$(printf '%s' "$js" | jq -r '.balances[] | select(.provider == "nokeyhere") | .state')" no_key
  assert_eq "$(printf '%s' "$js" | jq -r '.balances[] | select(.provider == "deadend") | .state')" unknown
  _quota_teardown
}

# A STUB THAT DISAGREES WITH THE TOOL IS THE BUG, NOT THE SAFETY NET. omp
# answers `{generatedAt, reports, accountsWithoutUsage, disabledCredentials,
# capacity}`; a mapping that reads any other shape drops every row and falls
# back silently. The fixture is pinned to the real shape here, and where omp
# is actually installed its own top-level keys are compared.
test_the_omp_fixture_is_the_shape_the_tool_answers() {
  local keys; keys="$(jq -r 'keys | sort | join(",")' "$(fixture omp-usage.json)")"
  assert_eq "$keys" 'accountsWithoutUsage,capacity,disabledCredentials,generatedAt,reports'
  # the identity fields the mapping depends on live under .metadata
  assert_eq "$(jq -r '[.reports[] | select(.metadata.accountId != null)] | length >= 5' "$(fixture omp-usage.json)")" true
  assert_eq "$(jq -r '[.reports[].limits[]? | select(.amount.usedFraction != null)] | length >= 10' "$(fixture omp-usage.json)")" true
  command -v omp >/dev/null 2>&1 || { echo "note: no omp here, so the fixture was not compared with its own answer"; return 0; }
  local live; live="$(omp usage --json 2>/dev/null | jq -r 'keys | sort | join(",")' 2>/dev/null || true)"
  [ -n "$live" ] || { echo "note: omp gave no usage here, so the fixture was not compared with its own answer"; return 0; }
  assert_eq "$live" "$keys"
}

# The row count is the whole point: a mapping that reads the wrong key yields
# nothing and every caller silently falls back to the old path, which is
# precisely how this shipped once. Zero rows from a document with six reports
# is a failure, not an empty answer.
test_the_omp_mapping_yields_a_row_per_report() {
  _quota_setup
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  assert_eq "$(_sub_omp_rows | grep -c .)" 6
}

# --- the two silences are not the same news ---------------------------------
#
# A box with no omp falls back quietly. omp that IS there and answers nothing
# usable falls back to the same stale reads - and read the same way it would
# be invisible. One line on stderr tells them apart.
test_omp_present_but_useless_says_so_on_stderr() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  mkdir -p "$T/bin"
  # omp is installed and answers a document this mapping cannot use: a shape
  # drift, an error body, a truncated response - all of them land here.
  cat >"$T/bin/omp" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  usage) printf '%s\n' '{"error":"unsupported","reports":null}' ;;
  auth-gateway) case "$2" in status) printf '%s\n' '{"ready":false}' ;; esac ;;
esac
EOF
  chmod +x "$T/bin/omp"
  export PATH="$T/bin:$PATH"
  . "$CEL_ROOT/lib/quota.sh"
  local err; err="$(subscription_list 2>&1 >/dev/null)"
  assert_contains "$err" 'omp is on PATH but produced no usable subscription rows'
  # and the fallback still answered, because the best available answer beats
  # no answer - the line is a warning, not a refusal
  local out; out="$(subscription_list 2>/dev/null)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude")] | length >= 1')" true
  # stdout stays a parseable document: the warning may never land in it
  case "$out" in *'omp is on PATH'*) printf 'the warning was printed to stdout\n' >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

test_a_box_without_omp_falls_back_in_silence() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  . "$CEL_ROOT/lib/quota.sh"
  local err; err="$(subscription_list 2>&1 >/dev/null)"
  [ -z "$err" ] || {
    printf 'a box with no omp complained about omp:\n%s\n' "$err" >&2; return 1; }
  _quota_stub_stop
  _quota_teardown
}

# The warning is about a source that answered badly, and the cached path asks
# nobody: the dashboard's poll must not print a
# line per draw about a tool they never ran.
test_the_cached_path_never_warns_about_omp() {
  _quota_setup
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  subscription_list >/dev/null 2>&1
  printf '#!/usr/bin/env bash\ncase "$1" in usage) printf "{}\\n" ;; esac\n' > "$T/bin/omp"
  local err; err="$(subscription_list --cached 2>&1 >/dev/null)"
  [ -z "$err" ] || {
    printf 'the cached path warned about a tool it never ran:\n%s\n' "$err" >&2; return 1; }
}

# --- the usage reader owns the vault ----------------------------------------
#
# CLIProxyAPI is the ONE credential store on the box and celestial reads usage
# from those credentials itself, so `cel quota` describes exactly the accounts
# the workers run on.
#
# NOTHING HERE CALLS A PROVIDER AND NOTHING HERE TOUCHES THE REAL VAULT: the
# fixture auth-dir is built under mktemp in CLIProxyAPI's own filename and JSON
# shapes (`claude-<hash>-<email>.json`, `codex-<hash>-<email>-<plan>.json`,
# access/refresh token plus `account.email_address` / `account.uuid` /
# `organization.uuid`), and every endpoint is a stub on 127.0.0.1.

# One stub for usage - claude, codex and opencode - AND A TOKEN ENDPOINT THAT
# EXISTS ONLY AS A TRAP. celestial never refreshes: CLIProxyAPI is the only
# refresher on this box, because both providers rotate the refresh token when
# it is used and a second refresher retires the one the gateway has stored. The
# stub answers `/oauth/token` and records every hit so a test can fail the
# moment that call reappears; nothing in lib/quota.sh knows the address.
#
# It answers 401 to any bearer that is not in its `fresh` list, which is what
# an expired access token looks like from here.
_cpa_stub_server() { # <claude-json> <codex-json> <opencode-json>
  printf '%s' "$1" > "$T/claude.json"
  printf '%s' "$2" > "$T/codex.json"
  printf '%s' "$3" > "$T/opencode.json"
  cat >"$T/cpastub.mjs" <<'EOF'
import { createServer } from 'node:http';
import { appendFileSync, existsSync, readFileSync, writeFileSync } from 'node:fs';
const dir = process.env.STUB_DIR;
// See the note on the other stub: the server ends itself after a minute so a
// failed assertion that skips the cleanup line cannot hold the suite lock.
setTimeout(() => process.exit(0), 60000);
const read = (n) => (existsSync(`${dir}/${n}`) ? readFileSync(`${dir}/${n}`, 'utf8') : '');
const fresh = () => read('fresh').split('\n').map((x) => x.trim()).filter(Boolean);
const s = createServer((req, res) => {
  let body = '';
  req.on('data', (c) => { body += c; });
  req.on('end', () => {
    appendFileSync(`${dir}/hits`, `${req.method} ${req.url}\n`);
    const auth = String(req.headers.authorization || '').replace(/^Bearer /i, '');
    const json = (code, o) => {
      res.writeHead(code, { 'content-type': 'application/json' });
      res.end(typeof o === 'string' ? o : JSON.stringify(o));
    };
    if (req.url.includes('/oauth/token')) {
      // Recorded, and answered generously ON PURPOSE: a trap that refused
      // would let a reader that called it still look correct.
      appendFileSync(`${dir}/refreshes`, `${body}\n`);
      const t = `refreshed-access-${fresh().length}`;
      writeFileSync(`${dir}/fresh`, fresh().concat([t]).join('\n') + '\n');
      return json(200, { access_token: t, refresh_token: 'fixture-refresh-rotated', expires_in: 3600 });
    }
    // CLIProxyAPI's management listing, answered from `auth-files.json` when
    // a test writes one; the bearer it was asked with is recorded.
    if (req.url.startsWith('/v0/management/auth-files')) {
      appendFileSync(`${dir}/mgmt-auth`, `${req.headers.authorization || ''}\n`);
      const f = read('auth-files.json');
      return f ? json(200, f) : json(404, { error: 'not found' });
    }
    // `codes`: `<token> <status> [body]` per line answers that bearer with
    // exactly that status and body, before any other rule. `<token> never`
    // is not answered at all; `retry` is the Retry-After the others carry.
    const coded = read('codes').split('\n').map((x) => x.trim().split(' '))
      .find(([t]) => t && t === auth);
    if (coded) {
      if (coded[1] === 'never') return undefined;
      const retry = read('retry').trim();
      res.writeHead(Number(coded[1]), { 'content-type': 'application/json', ...(retry ? { 'retry-after': retry } : {}) });
      return res.end(coded.slice(2).join(' '));
    }
    if (!fresh().includes(auth)) return json(401, { error: 'token_expired' });
    if (req.url.includes('codex')) return json(200, read('codex.json'));
    if (req.url.includes('zen')) return json(200, read('opencode.json'));
    return json(200, read('claude.json'));
  });
});
s.listen(0, '127.0.0.1', () => { writeFileSync(`${dir}/port`, String(s.address().port)); });
EOF
  export STUB_DIR="$T"
  rm -f "$T/port" "$T/hits" "$T/refreshes"
  node "$T/cpastub.mjs" >"$T/cpastub.log" 2>&1 </dev/null & STUB_PID=$!
  # shellcheck disable=SC2064
  trap "kill $STUB_PID 2>/dev/null || true" EXIT INT TERM
  local i=0
  while [ ! -s "$T/port" ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$T/port" ] || {
    printf 'cpa stub never listened after 20s; its log:\n%s\n' "$(cat "$T/cpastub.log" 2>/dev/null)"
    return 1
  }
  local base="http://127.0.0.1:$(cat "$T/port")"
  export CEL_SUB_ANTHROPIC_URL="$base/api/oauth/usage"
  export CEL_SUB_CODEX_URL="$base/backend-api/codex-wham/usage"
  export CEL_SUB_OPENCODE_URL="$base/zen/go/v1/usage"
}

# The Anthropic OAuth usage answer, with a SCOPED weekly window beside the
# account-wide one. Fable is not named anywhere in the reader: the scope is
# read off the key, so the next scoped window appears without a code change.
_cpa_claude_body() {
  jq -nc '{five_hour: {utilization: 16, resets_at: "2099-09-18T09:00:00Z"},
           seven_day: {utilization: 41, resets_at: "2099-09-19T19:00:00Z"},
           seven_day_fable: {utilization: 31, resets_at: "2099-09-19T19:00:00Z"}}'
}

_cpa_opencode_body() {
  jq -nc '{limits: [
    {label: "5 hours", window: {id: "5h", durationMs: 18000000, resetsAt: "2099-09-18T09:00:00Z"},
     amount: {used: 1, limit: 10, usedFraction: 0.1}},
    {label: "7 days", window: {id: "7d", durationMs: 604800000, resetsAt: "2099-09-19T19:00:00Z"},
     amount: {used: 5, limit: 10, usedFraction: 0.5}},
    {label: "7 days (gadget)", window: {id: "7d", durationMs: 604800000, resetsAt: "2099-09-19T19:00:00Z"},
     amount: {used: 2, limit: 10, usedFraction: 0.2}}]}'
}

# CLIProxyAPI's vault: one OAuth JSON per account, named
# `claude-<hash>-<email>.json` / `codex-<hash>-<email>-<plan>.json`.
_cpa_vault() { # [--expired]
  local exp="2099-01-01T00:00:00Z"
  [ "${1:-}" = --expired ] && exp="2020-01-01T00:00:00Z"
  export CEL_CPA_AUTH_DIR="$T/cpa-auth"
  mkdir -p "$CEL_CPA_AUTH_DIR"; chmod 700 "$CEL_CPA_AUTH_DIR"
  jq -nc --arg e "$exp" '{type: "claude", access_token: "fixture-cpa-claude-one",
    refresh_token: "fixture-cpa-refresh-one", expire: $e,
    account: {email_address: "one@example.invalid", uuid: "ant-one"},
    organization: {uuid: "org-one"}}' > "$CEL_CPA_AUTH_DIR/claude-aaaa1111-one@example.invalid.json"
  jq -nc --arg e "$exp" '{type: "claude", access_token: "fixture-cpa-claude-two",
    refresh_token: "fixture-cpa-refresh-two", expire: $e,
    account: {email_address: "two@example.invalid", uuid: "ant-two"},
    organization: {uuid: "org-two"}}' > "$CEL_CPA_AUTH_DIR/claude-bbbb2222-two@example.invalid.json"
  jq -nc --arg e "$exp" '{type: "codex", access_token: "fixture-cpa-codex-three",
    refresh_token: "fixture-cpa-refresh-three", expire: $e, email: "three@example.invalid",
    account: {email_address: "three@example.invalid", uuid: "cx-three"}}' \
    > "$CEL_CPA_AUTH_DIR/codex-cccc3333-three@example.invalid-plus.json"
  jq -nc --arg e "$exp" '{type: "codex", access_token: "fixture-cpa-codex-four",
    refresh_token: "fixture-cpa-refresh-four", expire: $e, email: "four@example.invalid",
    account: {email_address: "four@example.invalid", uuid: "cx-four"}}' \
    > "$CEL_CPA_AUTH_DIR/codex-dddd4444-four@example.invalid-pro.json"
  # every access token in the vault is live unless a test says otherwise
  printf '%s\n' fixture-cpa-claude-one fixture-cpa-claude-two \
    fixture-cpa-codex-three fixture-cpa-codex-four > "$T/fresh"
}

_cpa_opencode_auth() {
  mkdir -p "$HOME/.local/share/opencode"
  jq -nc '{opencode: {type: "oauth", access: "fixture-opencode-token"}}' \
    > "$HOME/.local/share/opencode/auth.json"
  printf 'fixture-opencode-token\n' >> "$T/fresh"
}

test_the_cliproxy_vault_is_the_source_and_every_account_is_its_own_row() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude")] | length')" 2
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "codex")] | length')" 2
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | .label] | sort | join(",")')" \
    'four@example.invalid,one@example.invalid,three@example.invalid,two@example.invalid'
  # each account carries its OWN windows, and a scoped one nobody named in code
  local row; row="$(printf '%s' "$out" | jq -c '.[] | select(.account == "ant-one")')"
  assert_eq "$(printf '%s' "$row" | jq -r '.windows | length')" 3
  assert_eq "$(printf '%s' "$row" | jq -r '.windows[] | select(.scope == "Fable") | .used_pct')" 31
  assert_eq "$(printf '%s' "$row" | jq -r '[.windows[] | select(.name == "7d")] | length')" 2
  case "$out" in *fixture-cpa-claude-one*|*fixture-cpa-refresh-one*)
    printf 'the vault reader printed a token\n' >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

# THE VAULT'S OWNER IS THE ONLY REFRESHER. CLIProxyAPI runs a 15-minute
# auto-refresh loop over every credential it holds
# (`sdk/cliproxy/service_lifecycle.go:91-93`), serialised per auth id
# (`sdk/cliproxy/auth/conductor.go:196-201`), and persists what comes back. Both
# providers can ROTATE the refresh token on use - Anthropic's own client keeps
# the old one only `if tokenResp.RefreshToken == ""`
# (`internal/auth/claude/anthropic_auth.go:579-580`), and CPA's Codex path has a
# `refresh_token_reused` branch (`internal/auth/codex/openai_auth.go:336`)
# precisely because auth.openai.com enforces rotation - so a second refresher
# that discards the rotated token leaves the vault's stored one DEAD on the
# server: valid JSON in the file, and CLIProxyAPI failing at its next refresh.
# A status read may not do that, so celestial does not refresh at all. It
# presents what the vault holds and says so when that is stale.
test_the_usage_reader_never_calls_a_token_endpoint() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault --expired
  . "$CEL_ROOT/lib/quota.sh"
  subscription_list >/dev/null 2>&1
  [ -s "$T/refreshes" ] && {
    printf 'the usage reader posted to a token endpoint and can burn the vault refresh token:\n%s\n' \
      "$(cat "$T/refreshes")" >&2; return 1; }
  case "$(cat "$T/hits" 2>/dev/null)" in *oauth/token*)
    printf 'the usage reader hit a token endpoint\n' >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

# An access token CLIProxyAPI has not refreshed is a row that says what to do
# about it. The old Codex path read a raw token, never noticed it had gone
# stale, and printed `unreadable` for sixteen days - a word that reads like a
# transient fault and gets waited out.
test_a_stale_vault_token_reads_as_stale_not_unreadable() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault --expired
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  # STALE IS ITS OWN STATE. Nothing is broken: CLIProxyAPI - the only thing
  # that may refresh this - simply has not yet. Calling that a login sends the
  # owner to a browser to fix nothing; calling it unreadable gets it waited out.
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.extra.state == "stale")] | length')" 4
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.extra.state == "unreadable")] | length')" 0
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.extra.state == "needs_login")] | length')" 0
  assert_contains "$(printf '%s' "$out" | jq -r '.[0].extra.reason')" 'serves traffic'
  assert_contains "$(cmd_quota --refresh 2>/dev/null)" 'token stale'
  _quota_stub_stop
  _quota_teardown
}

# A STALE TOKEN THE GATEWAY ALREADY FAILED TO REFRESH IS A LOGIN (AH-261118).
# A refresh token the provider refused (`invalid grant`) never comes back on
# its own, and the account read "refreshed next time this account serves
# traffic" for fifteen hours. CLIProxyAPI keeps the outcome of its last
# refresh per file; the reader asks for it once per list, read-only, with the
# management secret that already exists - and still never refreshes.
_cpa_gateway_fixture() { # [key-mode]
  export CEL_GATEWAY_STATE="$T/gw" CEL_CPA_GATEWAY_URL="http://127.0.0.1:$(cat "$T/port")"
  mkdir -p "$CEL_GATEWAY_STATE"; chmod 700 "$CEL_GATEWAY_STATE"
  printf 'fixture-mgmt-secret\n' > "$CEL_GATEWAY_STATE/management-key"
  chmod "${1:-600}" "$CEL_GATEWAY_STATE/management-key"
  jq -nc '{files: [
    {name: "claude-aaaa1111-one@example.invalid.json", status: "error",
     status_message: "invalid grant (retrying)", unavailable: true, access_token: "fixture-gw-leak"},
    {name: "claude-bbbb2222-two@example.invalid.json", status: "active", status_message: ""},
    {name: "codex-cccc3333-three@example.invalid-plus.json", status: "error",
     status_message: "network unreachable"}]}' > "$T/auth-files.json"
}

test_a_vault_token_the_gateway_cannot_refresh_reads_as_needs_login() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault --expired
  _cpa_gateway_fixture
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  local one; one="$(printf '%s' "$out" | jq -c '.[] | select(.account == "ant-one") | .extra')"
  assert_eq "$(printf '%s' "$one" | jq -r .state)" needs_login
  assert_eq "$(printf '%s' "$one" | jq -r .reason)" \
    'needs login: cel gateway login claude - the gateway cannot refresh it (invalid grant (retrying))'
  # a refresh that has not failed is still only stale; one that failed some
  # other way is stale and says how
  assert_contains "$(printf '%s' "$out" | jq -r '.[] | select(.account == "ant-two") | .extra.reason')" 'serves traffic'
  assert_eq "$(printf '%s' "$out" | jq -r '.[] | select(.account == "cx-three") | .extra | "\(.state): \(.reason)"')" \
    'stale: token stale - the gateway refresh is failing (network unreachable); see cel gateway status'
  assert_eq "$(printf '%s' "$out" | jq -r '.[] | select(.account == "cx-four") | .extra.state')" stale
  # asked once, with the existing secret; nothing refreshed, nothing leaked
  assert_eq "$(grep -c '^GET /v0/management/auth-files' "$T/hits")" 1
  assert_eq "$(cat "$T/mgmt-auth")" 'Bearer fixture-mgmt-secret'
  [ ! -s "$T/refreshes" ] || { printf 'the reader refreshed a token\n' >&2; return 1; }
  case "$out" in *fixture-gw-leak*|*fixture-mgmt-secret*|*fixture-cpa-*)
    printf 'the reader printed a secret\n' >&2; return 1;; esac
  assert_contains "$(cmd_quota --refresh 2>/dev/null)" 'needs login: cel gateway login claude - the gateway cannot refresh it'
  unset CEL_CPA_GATEWAY_URL CEL_GATEWAY_STATE
  _quota_stub_stop
  _quota_teardown
}

# The secret is read, never made, and only from a file nobody else can read;
# a vault the gateway is not named for is never asked about.
test_the_gateway_is_asked_only_with_a_private_existing_secret() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault --expired
  _cpa_gateway_fixture 644
  . "$CEL_ROOT/lib/quota.sh"
  assert_eq "$(subscription_list | jq -r '[.[] | select(.extra.state == "stale")] | length')" 4
  rm -f "$CEL_GATEWAY_STATE/management-key"
  assert_eq "$(subscription_list | jq -r '[.[] | select(.extra.state == "stale")] | length')" 4
  [ ! -e "$CEL_GATEWAY_STATE/management-key" ] || { printf 'the reader minted a management key\n' >&2; return 1; }
  _cpa_gateway_fixture
  unset CEL_CPA_GATEWAY_URL
  assert_eq "$(subscription_list | jq -r '[.[] | select(.extra.state == "stale")] | length')" 4
  if grep -q '/v0/management' "$T/hits" 2>/dev/null; then printf 'the gateway was asked\n' >&2; return 1; fi
  unset CEL_GATEWAY_STATE
  _quota_stub_stop
  _quota_teardown
}

# HOURS ON A LAST-KNOWN NUMBER IS A FLOOR, NOT A PACE (AH-261118). The window
# is still drawn, but it is `unread`: never projected, and quota_unread names
# the account, when it was last read, why, and what to do.
test_a_last_known_window_read_hours_ago_is_unread_and_not_forecast() {
  . "$CEL_ROOT/lib/quota.sh"
  local r old recent subs
  r="$(_reset_iso 86400)"
  old="$(date -u -d "@$(( $(date +%s) - 3 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  recent="$(date -u -d "@$(( $(date +%s) - 600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  # 90% with a day of seven left is on pace for ~105%
  subs="$(jq -nc --arg r "$r" --arg o "$old" --arg n "$recent" '[
    {provider: "claude", account: "ana", label: "ana@alpha.test",
     windows: [{name: "7d", used_pct: 90, resets_at: $r, stale: true, read_at: $o},
               {name: "7d", scope: "Fable", used_pct: 37, resets_at: $r, stale: true, read_at: $o}],
     extra: {state: "needs_login", reason: "needs login: cel gateway login claude - the gateway cannot refresh it (invalid grant)"}},
    {provider: "claude", account: "ben", label: "ben@alpha.test",
     windows: [{name: "7d", used_pct: 90, resets_at: $r, stale: true, read_at: $n}],
     extra: {state: "unreadable", reason: "the usage endpoint could not be read - it may be down"}},
    {provider: "claude", account: "cy", label: "cy@alpha.test",
     windows: [{name: "7d", used_pct: 50, resets_at: $r, stale: true, read_at: $o}],
     extra: {state: "stale", reason: "token stale - refreshed next time this account serves traffic"}},
    {provider: "claude", account: "di", label: "di@alpha.test",
     windows: [{name: "7d", used_pct: 50, resets_at: $r, stale: true, read_at: $o}],
     extra: {state: "disabled", reason: "top-up is off", failed: {why: "it answered HTTP 503", read_at: $o}}}]')"
  assert_eq "$(printf '%s' "$subs" | jq -c '.[0]' | sub_row_now | jq -c '[.windows[].unread]')" '[true,true]'
  assert_eq "$(printf '%s' "$subs" | jq -c '.[1]' | sub_row_now | jq -c '[.windows[].unread]')" '[null]'
  # ben's ten-minute-old reading still forecasts; ana's three-hour-old one does not
  assert_eq "$(printf '%s' "$subs" | quota_at_risk | jq -r '[.[].who] | join(",")')" 'ben@alpha.test'
  local u; u="$(printf '%s' "$subs" | quota_unread)"
  assert_eq "$(printf '%s' "$u" | jq -r '[.[].who] | join(",")')" 'ana@alpha.test,cy@alpha.test,di@alpha.test'
  assert_eq "$(printf '%s' "$u" | jq -r '.[2].why')" 'it answered HTTP 503 - see cel quota'
  assert_eq "$(printf '%s' "$u" | jq -c '.[0] | [.read_at, .state, .last]')" "[\"$old\",\"needs_login\",[\"7d 90% not forecast\",\"7d Fable 37% not forecast\"]]"
  assert_eq "$(printf '%s' "$u" | jq -r '.[0].why')" \
    'needs login: cel gateway login claude - the gateway cannot refresh it (invalid grant)'
  assert_contains "$(printf '%s' "$u" | jq -r '.[1].why')" 'the gateway is not refreshing it: see cel gateway status, and sign in again (cel gateway login claude)'
  # a window whose reset has passed is reset, never unread
  subs="$(jq -nc --arg r "$(_reset_iso -60)" --arg o "$old" '[{provider: "claude", label: "ana",
    windows: [{name: "5h", used_pct: 97, resets_at: $r, stale: true, read_at: $o}], extra: {state: "stale"}}]')"
  assert_eq "$(printf '%s' "$subs" | quota_unread | jq length)" 0
}

# BUT A SPENT ONE STAYS SPENT. An unread window at 100% is still at risk and
# still said - as spent, as of when it was last read - never projected.
test_an_unread_spent_window_stays_at_risk_and_says_when_it_was_read() {
  . "$CEL_ROOT/lib/quota.sh"
  local r old subs a u
  r="$(_reset_iso 86400)"
  old="$(date -u -d "@$(( $(date +%s) - 3 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  subs="$(jq -nc --arg r "$r" --arg o "$old" '[
    {provider: "claude", account: "ana", label: "ana@alpha.test",
     windows: [{name: "7d", used_pct: 100, resets_at: $r, stale: true, read_at: $o},
               {name: "7d", scope: "Fable", used_pct: 37, resets_at: $r, stale: true, read_at: $o}],
     extra: {state: "needs_login", reason: "needs login: cel gateway login claude"}}]')"
  a="$(printf '%s' "$subs" | quota_at_risk)"
  assert_eq "$(printf '%s' "$a" | jq -c '[.[] | [.window, .scope, .used_pct, .projected_pct, .unread]]')" '[["7d",null,100,100,true]]'
  assert_eq "$(printf '%s' "$a" | jq -r '.[0].say')" "100% spent (last known, not read since $old)"
  u="$(printf '%s' "$subs" | quota_unread)"
  assert_eq "$(printf '%s' "$u" | jq -c '.[0].last')" '["7d 100% spent","7d Fable 37% not forecast"]'
  # a read time nobody kept is said as unknown, never `null`
  subs="$(jq -nc --arg r "$r" '[{provider: "claude", label: "ana", extra: {state: "stale"},
    windows: [{name: "7d", used_pct: 100, resets_at: $r, stale: true, unread: true, read_at: null}]}]')"
  assert_eq "$(printf '%s' "$subs" | quota_at_risk | jq -r '.[0].say')" '100% spent (last known, not read since unknown time)'
}

# THE GATEWAY IS ASKED ONCE A MINUTE, not once a list: a gateway that is down
# costs one timeout per TTL, not one per steward tick and per `cel quota`. The
# answer is cached 0600, and a failed read is cached too.
test_the_gateway_states_read_is_cached_for_the_ttl() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault --expired
  _cpa_gateway_fixture
  . "$CEL_ROOT/lib/quota.sh"
  subscription_list >/dev/null
  assert_eq "$(subscription_list | jq -r '.[] | select(.account == "ant-one") | .extra.state')" needs_login
  assert_eq "$(grep -c '^GET /v0/management/auth-files' "$T/hits")" 1
  assert_eq "$(stat -c %a "$CEL_CACHE/gateway-states.json")" 600
  # past the TTL it is asked again; a gateway that answers nothing is cached
  # as nothing, and asked no sooner
  touch -d "@$(( $(date +%s) - 120 ))" "$CEL_CACHE/gateway-states.json"
  rm -f "$T/auth-files.json"
  subscription_list >/dev/null; subscription_list >/dev/null
  assert_eq "$(grep -c '^GET /v0/management/auth-files' "$T/hits")" 2
  assert_eq "$(subscription_list | jq -r '.[] | select(.account == "ant-one") | .extra.state')" stale
  assert_eq "$(grep -c '^GET /v0/management/auth-files' "$T/hits")" 2
  # a cache from the future (a clock step) is stale, never fresh forever
  touch -d "@$(( $(date +%s) + 3600 ))" "$CEL_CACHE/gateway-states.json"
  subscription_list >/dev/null
  assert_eq "$(grep -c '^GET /v0/management/auth-files' "$T/hits")" 3
  unset CEL_CPA_GATEWAY_URL CEL_GATEWAY_STATE
  _quota_stub_stop
  _quota_teardown
}

# NOR THROUGH A PROXY. curl honours http_proxy even for 127.0.0.1, and the
# proxy would be handed the management key. Here the "proxy" is the stub
# itself: a request sent through it arrives in absolute form
# (`GET http://...`) and is refused, so the account would read `stale`.
test_the_management_key_never_goes_through_a_proxy() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault --expired
  _cpa_gateway_fixture
  . "$CEL_ROOT/lib/quota.sh"
  local proxy; proxy="http://127.0.0.1:$(cat "$T/port")"
  assert_eq "$(http_proxy="$proxy" HTTP_PROXY="$proxy" https_proxy="$proxy" HTTPS_PROXY="$proxy" \
    ALL_PROXY="$proxy" all_proxy="$proxy" NO_PROXY= no_proxy= \
    subscription_list | jq -r '.[] | select(.account == "ant-one") | .extra.state')" needs_login
  if grep -q '^[A-Z]* http' "$T/hits"; then printf 'a request went through the proxy:\n%s\n' "$(cat "$T/hits")" >&2; return 1; fi
  assert_eq "$(grep -c '^GET /v0/management/auth-files' "$T/hits")" 1
  unset CEL_CPA_GATEWAY_URL CEL_GATEWAY_STATE
  _quota_stub_stop
  _quota_teardown
}

# THE MANAGEMENT SECRET NEVER LEAVES THE MACHINE: a gateway URL that is not
# loopback is refused before the key is read, whatever it resolves to.
test_the_management_key_is_sent_to_loopback_only() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault --expired
  _cpa_gateway_fixture
  . "$CEL_ROOT/lib/quota.sh"
  local port u; port="$(cat "$T/port")"
  for u in "http://localhost.example.invalid:$port" "http://127.0.0.2:$port" "http://user@127.0.0.1:$port" \
           "ftp://127.0.0.1:$port" "http://127.0.0.1.example.invalid:$port" "127.0.0.1:$port"; do
    if url_is_loopback "$u"; then printf 'accepted a non-loopback gateway URL: %s\n' "$u" >&2; return 1; fi
  done
  for u in "http://127.0.0.1:$port" "http://localhost:$port/" "http://LOCALHOST:$port" "http://[::1]:$port" "https://127.0.0.1"; do
    url_is_loopback "$u" || { printf 'refused a loopback gateway URL: %s\n' "$u" >&2; return 1; }
  done
  # a gateway URL that is not loopback is never sent the key, nor cached
  export CEL_CPA_GATEWAY_URL="http://gateway.example.invalid:$port"
  assert_eq "$(_cpa_gateway_states)" '{}'
  assert_eq "$(subscription_list | jq -r '.[] | select(.account == "ant-one") | .extra.state')" stale
  if grep -q '/v0/management' "$T/hits" 2>/dev/null; then printf 'the key went to a non-loopback URL\n' >&2; return 1; fi
  [ ! -e "$T/mgmt-auth" ] || { printf 'the key went to a non-loopback URL\n' >&2; return 1; }
  [ ! -e "$CEL_CACHE/gateway-states.json" ] || { printf 'a refused URL was cached\n' >&2; return 1; }
  unset CEL_CPA_GATEWAY_URL CEL_GATEWAY_STATE
  _quota_stub_stop
  _quota_teardown
}

# A token the vault calls LIVE and the provider rejects anyway is the other
# news: that credential is finished and only a human can replace it. Still not
# a refresh - the one call that must never happen is the one that would retire
# the vault's refresh token on the way to saying so.
test_a_rejected_vault_token_reads_as_needs_login() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  : > "$T/fresh"   # every token in the vault is rejected by the provider
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.extra.state == "needs_login")] | length')" 4
  [ -s "$T/refreshes" ] && { printf 'a rejected token was met with a refresh\n' >&2; return 1; }
  _quota_stub_stop
  _quota_teardown
}

# NO ANSWER IS NOT A REJECTION. Only a 401/403 is the provider refusing a
# credential; a 5xx, a refused connection or a 200 that is not usage is the
# endpoint failing, and sending the owner to log in again fixes none of them.
test_only_a_401_or_403_reads_as_needs_login() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  _cpa_opencode_auth
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  printf '%s\n' 'fixture-cpa-claude-one 403 {"error":"forbidden"}' \
    'fixture-cpa-claude-two 500 {"error":"boom"}' \
    'fixture-cpa-codex-three 200 not-json' \
    'fixture-cpa-codex-four 401 {"error":"token_expired"}' \
    'fixture-opencode-token 503 {"error":"down"}' > "$T/codes"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  local a want
  for a in ant-one:needs_login ant-two:unreadable cx-three:unreadable cx-four:needs_login opencode-go:unreadable; do
    want="${a#*:}"; a="${a%%:*}"
    assert_eq "$a=$(printf '%s' "$out" | jq -r --arg a "$a" '.[] | select(.account == $a) | .extra.state')" "$a=$want"
  done
  printf '%s\n' 'fixture-opencode-token 401 {"error":"expired"}' > "$T/codes"
  assert_eq "$(_sub_opencode_rows | jq -r '.extra.state')" needs_login
  [ -s "$T/refreshes" ] && { printf 'a failed read was met with a refresh\n' >&2; return 1; }
  _quota_stub_stop
  _quota_teardown
}

# A READ THAT FAILS SAYS WHAT HAPPENED (b267): the provider's own status, or that no answer came. Never a guess.
_one_read() { subscription_list | jq -c '.[] | select(.account == "ant-one") | .extra'; }
test_a_failed_read_says_what_happened() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  export CEL_SUB_ASK_SECS=1
  . "$CEL_ROOT/lib/quota.sh"
  local fail=0 code want got pre="the usage endpoint could not be read: "
  while IFS='|' read -r code want; do
    printf 'fixture-cpa-claude-one %s\n' "$code" > "$T/codes"
    got="$(_one_read | jq -r '.state + " | " + .reason')"
    [ "$got" = "unreadable | $pre$want" ] || { printf '%s\n  wanted %s\n  got    %s\n' "$code" "unreadable | $pre$want" "$got"; fail=1; }
  done <<'CASES'
429 {"error":"slow down"}|rate limited (HTTP 429)
503 down|it answered HTTP 503
200 not-json|it answered, but not with usage
never|no answer within 1 seconds
CASES
  # the CLIs' own sign-ins, read without the vault, say it in the same words
  printf 'fixture-direct 503\n' > "$T/codes"
  assert_eq "$(subscription_usage claude fixture-direct one | jq -r '.extra.reason')" "${pre}it answered HTTP 503" || fail=1
  printf 'fixture-direct 401\n' > "$T/codes"
  assert_eq "$(subscription_usage claude fixture-direct two | jq -c '.extra')" "{\"state\":\"unreadable\",\"reason\":\"${pre}the sign-in was refused (HTTP 401)\"}" || fail=1
  _quota_stub_stop
  _quota_teardown
  return "$fail"
}

# ONE FAILED READ IS NOT A BROKEN ACCOUNT. It goes on as it was, with its last reading and what went wrong, until its reads
# have failed for half an hour; a good read clears it, and a sign-in that is refused is said at once.
test_an_account_whose_reads_fail_is_unreadable_only_after_half_an_hour() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  . "$CEL_ROOT/lib/quota.sh"
  local f good fail=0
  assert_eq "$(_one_read)" '{"state":"enabled","reason":""}' || fail=1
  f="$(_sub_cache_file claude ant-one claude-aaaa1111-one@example.invalid.json)"
  touch -d '-5 minutes' "$f"; good="$(date -u -d "@$(stat -c %Y "$f")" +%Y-%m-%dT%H:%M:%SZ)"
  printf 'fixture-cpa-claude-one 503 down\n' > "$T/codes"
  assert_eq "$(_one_read | jq -c '[.state, .reason, .failed.why, .failed.read_at]')" "[\"enabled\",\"\",\"it answered HTTP 503\",\"$good\"]" || fail=1
  _age() { jq -c --arg s "$(date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ)" '.extra.failed.since = $s' "$f" > "$f.new" && mv "$f.new" "$f"; }
  _age '-29 minutes'
  assert_eq "$(_one_read | jq -c '[.state, .failed.read_at]')" "[\"enabled\",\"$good\"]" || fail=1
  _age '-31 minutes'
  assert_eq "$(_one_read | jq -c '[.state, .reason, .failed.read_at]')" "[\"unreadable\",\"the usage endpoint could not be read: it answered HTTP 503\",\"$good\"]" || fail=1
  assert_eq "$(subscription_list --cached | jq -c '.[] | select(.account == "ant-one") | [.windows[] | [.name, .used_pct, .stale, .read_at]] | first')" "[\"5h\",16,true,\"$good\"]" || fail=1
  # still failing: it does not start its half hour again
  assert_eq "$(_one_read | jq -r '.state')" unreadable || fail=1
  : > "$T/codes"
  assert_eq "$(_one_read)" '{"state":"enabled","reason":""}' || fail=1
  printf 'fixture-cpa-claude-one 403\n' > "$T/codes"
  assert_eq "$(_one_read | jq -r '.state')" needs_login || fail=1
  _quota_stub_stop
  _quota_teardown
  return "$fail"
}

# A RATE LIMIT THAT SAYS WHEN TO COME BACK IS KEPT TO: nothing asks for that account before then, a refresh included, and
# the wait is no second failure. Without a time, or with one already past, the next read asks as it always did.
test_a_rate_limited_account_is_not_asked_before_the_time_it_was_given() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  # one account, so a hit is a read of it
  rm -f "$CEL_CPA_AUTH_DIR"/claude-bbbb* "$CEL_CPA_AUTH_DIR"/codex-*
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  . "$CEL_ROOT/lib/quota.sh"
  local fail=0 f hold at
  _reads() { grep -c '/oauth/usage' "$T/hits"; }
  f="$(_sub_cache_file claude ant-one claude-aaaa1111-one@example.invalid.json)"; hold="${f%.json}.hold"
  for at in 600 "$(LC_ALL=C date -u -d '+10 minutes' '+%a, %d %b %Y %H:%M:%S GMT')"; do
    # each starts from an account that works
    rm -f "$hold"; : > "$T/codes"; _one_read >/dev/null
    printf 'fixture-cpa-claude-one 429 slow\n' > "$T/codes"; printf '%s' "$at" > "$T/retry"; : > "$T/hits"
    assert_eq "$(_one_read | jq -r '.state + " | " + .failed.why')" "enabled | rate limited (HTTP 429), not asked again before $(date -d "@$(cat "$hold")" +%H:%M)" || fail=1
    [ $(( $(cat "$hold") - $(date +%s) )) -gt 590 ] || { echo "the time given was not kept: $at"; fail=1; }
    # its half hour is long over, but it has not been asked again, so it is not called unreadable
    jq -c '.extra.failed.since = "2026-01-01T00:00:00Z"' "$f" > "$f.new" && mv "$f.new" "$f"
    assert_eq "$(_one_read | jq -r '.state')" enabled || fail=1
    cmd_quota --refresh >/dev/null 2>&1
    assert_eq "$(_reads)" 1 || { echo "  after: $at"; fail=1; }
  done
  # the time has come: it is asked, and a good answer clears everything
  date -d '-1 second' +%s > "$hold"; : > "$T/codes"
  assert_eq "$(_one_read)" '{"state":"enabled","reason":""}' || fail=1
  assert_eq "$(_reads)" 2 || fail=1
  [ ! -e "$hold" ] || { echo "a time that is past was kept"; fail=1; }
  printf 'fixture-cpa-claude-one 429 slow\n' > "$T/codes"
  # years away: a week, no more
  for at in 999999999 99999999999999999999 'Fri, 01 Jan 2060 00:00:00 GMT'; do
    rm -f "$hold"; printf '%s' "$at" > "$T/retry"; _one_read >/dev/null
    [ $(( $(cat "$hold") - $(date +%s) )) -le 604800 ] && [ $(( $(cat "$hold") - $(date +%s) )) -gt 604700 ] \
      || { echo "not kept to a week: $at"; fail=1; }
  done
  rm -f "$hold"
  for at in '' 0 soon 'Thu, 01 Jan 2026 00:00:00 GMT'; do
    printf '%s' "$at" > "$T/retry"; : > "$T/hits"
    _one_read >/dev/null; _one_read >/dev/null
    assert_eq "$(_reads)" 2 || { echo "  Retry-After: '$at'"; fail=1; }
  done
  _quota_stub_stop
  _quota_teardown
  return "$fail"
}

test_an_unreachable_usage_endpoint_is_unreadable_not_a_login() {
  _quota_setup
  _cpa_vault
  _cpa_opencode_auth
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  export CEL_SUB_ANTHROPIC_URL="http://127.0.0.1:1/api/oauth/usage"
  export CEL_SUB_CODEX_URL="http://127.0.0.1:1/backend-api/codex-wham/usage"
  export CEL_SUB_OPENCODE_URL="http://127.0.0.1:1/zen/go/v1/usage"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.extra.state == "unreadable")] | length')" 5
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.extra.state == "needs_login")] | length')" 0
  _quota_teardown
}

# The cache file holding <account>'s row, found by content: the name is not
# the identity.
_cache_file_for() { # <account>
  local f
  for f in "$CEL_CACHE"/subscription-*.json; do
    [ "$(jq -r '.account' "$f" 2>/dev/null)" = "$1" ] && { printf '%s' "$f"; return 0; }
  done
  return 1
}

# A READER MID-PUBLICATION SEES A WHOLE FILE. A file rewritten in place is
# empty for an instant, and the fleet path folding one bad file used to blank
# every subscription on the dashboard.
test_a_cache_rewrite_replaces_the_file_rather_than_truncating_it() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  mkdir -p "$T/empty"; export PATH="$T/empty:/usr/bin:/bin"
  . "$CEL_ROOT/lib/quota.sh"
  subscription_list >/dev/null
  local f before; f="$(_cache_file_for cx-three)"; before="$(stat -c %i "$f")"
  subscription_list >/dev/null
  f="$(_cache_file_for cx-three)"
  [ "$(stat -c %i "$f")" != "$before" ] || {
    printf 'the cache file was rewritten in place (inode %s), so a reader can see it half-written\n' "$before" >&2
    return 1; }
  assert_eq "$(stat -c %a "$f")" 600
  _quota_stub_stop
  _quota_teardown
}

test_one_partial_cache_file_does_not_blank_the_cached_list() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  mkdir -p "$CEL_CACHE"
  jq -nc '{provider: "codex", account: "cx-whole", label: "whole", source: "cliproxy",
           windows: [], extra: {state: "enabled", reason: ""}}' > "$CEL_CACHE/subscription-codex-whole.json"
  printf '{"provider":"claude","acc' > "$CEL_CACHE/subscription-claude-half.json"
  assert_eq "$(subscription_list --cached | jq -r '[.[].account] | join(",")')" cx-whole
  _quota_teardown
}

# ONE WRITER OF THE CACHE SET AT A TIME: a list does not publish or sweep while
# another holds the cache lock.
test_cache_publication_waits_for_the_cache_lock() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  mkdir -p "$T/empty" "$CEL_CACHE"; export PATH="$T/empty:/usr/bin:/bin"
  . "$CEL_ROOT/lib/quota.sh"
  local held
  ( trap - EXIT INT TERM
    flock "$CEL_CACHE/.subscription.lock" -c "touch '$T/held'; sleep 2; touch '$T/released'" ) & held=$!
  local i=0
  while [ ! -e "$T/held" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  subscription_list >/dev/null
  [ -e "$T/released" ] || {
    printf 'the list published while another writer held the cache lock\n' >&2
    wait "$held"; return 1; }
  wait "$held"
  _cache_file_for cx-three >/dev/null || { printf 'nothing was published after the lock\n' >&2; return 1; }
  _quota_stub_stop
  _quota_teardown
}

# AN ACCOUNT ID IS NOT A PATH. It comes out of a credential or provider
# document; a `/` or `..` in one must neither escape the cache directory nor
# lose the row, and odd-but-legal ids must round-trip intact.
test_account_ids_never_become_cache_paths() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  export CEL_CPA_AUTH_DIR="$T/no-vault-here"
  mkdir -p "$T/empty" "$CEL_CACHE/subscription-codex-x"; export PATH="$T/empty:/usr/bin:/bin"
  . "$CEL_ROOT/lib/quota.sh"
  local id ids=('x/../../escaped' '-leading-dash' 'with space' 'ünïcødé' '..')
  for id in "${ids[@]}"; do subscription_usage codex "$CX_TOKEN" "$id" >/dev/null 2>&1; done
  [ -e "$T/escaped.json" ] && { printf 'an account id wrote outside the cache: %s\n' "$T/escaped.json" >&2; return 1; }
  local cached; cached="$(subscription_list --cached)"
  for id in "${ids[@]}"; do
    assert_eq "$id:$(printf '%s' "$cached" | jq -r --arg a "$id" '[.[] | select(.account == $a)] | length')" "$id:1"
  done
  _quota_stub_stop
  _quota_teardown
}

# TWO WRITERS OF ONE VAULT CANNOT BOTH BE RIGHT, AND NEITHER MAY BE celestial.
# CLIProxyAPI serves live traffic from these files, refreshes them on its own
# loop, and persists the result under a per-auth lock celestial cannot join.
# Two of its readers at once must therefore leave the vault EXACTLY as
# CLIProxyAPI last wrote it - same bytes, same refresh token, and no refresh
# posted anywhere that could have invalidated that token server-side.
test_two_readers_leave_the_cliproxy_vault_byte_identical() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault --expired
  . "$CEL_ROOT/lib/quota.sh"
  local f="$CEL_CPA_AUTH_DIR/claude-aaaa1111-one@example.invalid.json"
  local before; before="$(cat "$f")"
  # `trap - EXIT` inside each subshell: the EXIT trap that kills the stub is
  # inherited by a background subshell, and the first one to finish would
  # otherwise shoot the server out from under the second.
  # The two readers BY PID: a bare `wait` also waits for the stub server,
  # which is this shell's child too and only leaves on its sixty-second dead
  # man's switch.
  local ra rb
  ( trap - EXIT INT TERM; CEL_CACHE="$T/cache-a" subscription_list >/dev/null 2>&1 ) & ra=$!
  ( trap - EXIT INT TERM; CEL_CACHE="$T/cache-b" subscription_list >/dev/null 2>&1 ) & rb=$!
  wait "$ra" "$rb"
  jq -e . "$f" >/dev/null 2>&1 || {
    printf 'the vault file is no longer valid JSON after two readers:\n%s\n' "$(cat "$f")" >&2
    return 1; }
  assert_eq "$(jq -r '.refresh_token' "$f")" fixture-cpa-refresh-one
  assert_eq "$(cat "$f")" "$before"
  # and that stored refresh token is still LIVE on the provider, because nobody
  # spent it: a rotating endpoint invalidates the old one on use.
  [ -s "$T/refreshes" ] && {
    printf 'a reader spent the vault refresh token; a rotating provider would now reject it\n' >&2
    return 1; }
  _quota_stub_stop
  _quota_teardown
}

# omp's path is the fallback until the new reader has proved itself on the live
# box: an empty or absent vault must degrade to exactly today's output.
test_an_absent_cliproxy_vault_falls_back_to_omp_unchanged() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  _omp_stub
  export CEL_CPA_AUTH_DIR="$T/no-vault-here"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  local expected; expected="$(_sub_omp_rows | _sub_fold)"
  assert_eq "$out" "$expected"
  mkdir -p "$CEL_CPA_AUTH_DIR"
  assert_eq "$(subscription_list)" "$expected"
  _quota_stub_stop
  _quota_teardown
}

# CLIProxyAPI does not hold opencode, so its row must come from opencode's own file.
test_opencode_still_reports_beside_the_vault_accounts() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  _cpa_opencode_auth
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list)"
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "opencode")] | length')" 1
  assert_eq "$(printf '%s' "$out" | jq -r '.[] | select(.provider == "opencode") | .windows | length')" 3
  assert_contains "$(cmd_quota --refresh 2>/dev/null)" 'opencode'
  case "$out" in *fixture-opencode-token*)
    printf 'the opencode read printed a token\n' >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

# THE RENDERERS DO NOT CHANGE. The dash card reads
# the row shape `_sub_omp_rows` produced; a new source that answers a different
# shape is a silent regression on three surfaces at once.
test_the_vault_rows_have_the_same_shape_as_the_omp_rows() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  local omp_keys cpa_keys omp_wkeys cpa_wkeys
  omp_keys="$(_sub_omp_rows | jq -s -r '[.[] | keys[]] | sort | unique | join(",")')"
  omp_wkeys="$(_sub_omp_rows | jq -s -r '[.[].windows[] | keys[]] | sort | unique | join(",")')"
  local rows; rows="$(subscription_list)"
  cpa_keys="$(printf '%s' "$rows" | jq -r '[.[] | keys[]] | sort | unique | join(",")')"
  cpa_wkeys="$(printf '%s' "$rows" | jq -r '[.[].windows[] | keys[]] | sort | unique | join(",")')"
  assert_eq "$cpa_keys" "$omp_keys"
  assert_eq "$cpa_wkeys" "$omp_wkeys"
  assert_eq "$(printf '%s' "$rows" | jq -r '[.[].extra | keys[]] | sort | unique | join(",")')" 'reason,state'
  _quota_stub_stop
  _quota_teardown
}

# The parity tool is run by hand on the live box before omp's path is
# removed: both readers, per account and per window.
test_the_parity_tool_prints_both_readers_side_by_side() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  _cpa_vault
  _omp_stub
  local out; out="$(bash "$CEL_ROOT/tools/quota-compare.sh" 2>/dev/null)"
  assert_contains "$out" 'cliproxy'
  assert_contains "$out" 'omp'
  assert_contains "$out" 'one@example.invalid'
  case "$out" in *fixture-cpa-claude-one*)
    printf 'the parity tool printed a token\n' >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

# ONE ANSWER TO "WHERE ARE THE CREDENTIALS". lib/gateway.sh owns the vault's
# location and publishes `gateway_auth_dir`; with no test seam set, the reader
# must find the accounts `cel gateway status` lists.
test_the_vault_is_found_where_cel_gateway_says_it_is() {
  _quota_setup
  _cpa_stub_server "$(_cpa_claude_body)" "$(_codex_body)" "$(_cpa_opencode_body)"
  export CEL_GATEWAY_STATE="$T/gwstate"
  _cpa_vault
  mkdir -p "$CEL_GATEWAY_STATE"
  mv "$CEL_CPA_AUTH_DIR" "$CEL_GATEWAY_STATE/auth"
  unset CEL_CPA_AUTH_DIR
  . "$CEL_ROOT/lib/quota.sh"
  assert_eq "$(_cpa_auth_dir)" "$CEL_GATEWAY_STATE/auth"
  assert_eq "$(subscription_list | jq -r '[.[] | select(.source == "cliproxy")] | length')" 4
  _quota_stub_stop
  _quota_teardown
}

# --- merge per account, not per source --------------------------------------
#
# A vault holding only Claude must not drop omp's Codex and opencode rows. An
# account is provider + email; whichever source can read it answers once.

_cpa_vault_claude_only() {
  export CEL_CPA_AUTH_DIR="$T/cpa-auth"
  mkdir -p "$CEL_CPA_AUTH_DIR"; chmod 700 "$CEL_CPA_AUTH_DIR"
  # CLIProxyAPI's real Claude file carries the email and NO uuid (`email` +
  # `type` only), so the join is by email.
  local n
  for n in one two; do
    jq -nc --arg n "$n" '{type: "claude", access_token: ("fixture-cpa-claude-" + $n),
      refresh_token: "r", expire: "2099-01-01T00:00:00Z",
      email: ($n + "@example.invalid")}' \
      > "$CEL_CPA_AUTH_DIR/claude-$n@example.invalid.json"
  done
  printf '%s\n' fixture-cpa-claude-one fixture-cpa-claude-two > "$T/fresh"
}

test_every_account_from_either_source_appears_exactly_once() {
  _quota_setup
  _cpa_stub_server "$(cat "$(fixture anthropic-oauth-usage.json)")" "$(_codex_body)" '{}'
  _cpa_vault_claude_only
  _omp_stub
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list 2>/dev/null)"
  # omp knows claude one/two/three, two codex and opencode; the vault knows
  # claude one/two. Six accounts, each once.
  assert_eq "$(printf '%s' "$out" | jq -r 'length')" 6
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | .provider + "|" + .label] | unique | length')" 6
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "codex")] | length')" 2
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "opencode")] | length')" 1
  # the vault answers for the accounts it holds
  assert_eq "$(printf '%s' "$out" | jq -r '[.[] | select(.provider == "claude" and .source == "cliproxy")] | length')" 2
  assert_eq "$(printf '%s' "$out" | jq -r '.[] | select(.label == "three@example.invalid") | .source')" omp
  _quota_stub_stop
  _quota_teardown
}

# A real Anthropic answer with the numbers changed: a dozen codename keys,
# most null, one (`nimbus_quill`) a real object with a null reset - and the
# authoritative `.limits[]` beside them. Codename keys must never become
# windows, and the Fable-scoped window must survive.
test_the_claude_reader_maps_limits_and_ignores_codename_keys() {
  _quota_setup
  _cpa_stub_server "$(cat "$(fixture anthropic-oauth-usage.json)")" "$(_codex_body)" '{}'
  _cpa_vault_claude_only
  . "$CEL_ROOT/lib/quota.sh"
  local row; row="$(subscription_list 2>/dev/null | jq -c '.[] | select(.label == "one@example.invalid")')"
  assert_eq "$(printf '%s' "$row" | jq -r '[.windows[] | .name + (if .scope then " " + .scope else "" end)] | join(",")')" \
    '5h,7d,7d Fable'
  assert_eq "$(printf '%s' "$row" | jq -r '.windows[] | select(.scope == "Fable") | .used_pct')" 31
  case "$row" in *nimbus*|*Nimbus*) printf 'a codename key became a window: %s\n' "$row" >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

# opencode's real auth file is keyed `opencode-go` and holds a `key`, and its
# usage answer is `{usage: {rolling, weekly, monthly}}`.
test_opencode_reads_its_real_auth_and_usage_shapes_beside_the_vault() {
  _quota_setup
  _cpa_stub_server "$(cat "$(fixture anthropic-oauth-usage.json)")" "$(_codex_body)" \
    '{"usage":{"rolling":{"status":"ok","percent":4,"resetsAt":"2099-09-18T09:00:40.089Z"},"weekly":{"status":"ok","percent":17,"resetsAt":"2099-09-21T00:00:00.000Z"},"monthly":{"status":"ok","percent":97,"resetsAt":"2099-09-30T04:41:25.000Z"}}}'
  _cpa_vault_claude_only
  mkdir -p "$HOME/.local/share/opencode"
  jq -nc '{"opencode-go": {type: "api", key: "fixture-opencode-go-key"}}' > "$HOME/.local/share/opencode/auth.json"
  printf 'fixture-opencode-go-key\n' >> "$T/fresh"
  . "$CEL_ROOT/lib/quota.sh"
  local out; out="$(subscription_list 2>/dev/null)"
  local row; row="$(printf '%s' "$out" | jq -c '.[] | select(.provider == "opencode")')"
  assert_eq "$(printf '%s' "$row" | jq -r '[.windows[] | .name + "=" + (.used_pct | tostring)] | join(",")')" '5h=4,7d=17,monthly=97'
  case "$out" in *fixture-opencode-go-key*) printf 'printed the opencode key\n' >&2; return 1;; esac
  _quota_stub_stop
  _quota_teardown
}

# The gate: every account and window omp reports must be in the merged list.
test_quota_compare_gate_fails_when_the_merge_loses_an_omp_window() {
  _quota_setup
  _cpa_stub_server "$(cat "$(fixture anthropic-oauth-usage.json)")" "$(_codex_body)" '{}'
  _cpa_vault_claude_only
  _omp_stub
  local out rc=0
  out="$(bash "$CEL_ROOT/tools/quota-compare.sh" --gate 2>&1)" || rc=$?
  assert_eq "$rc" 0
  assert_contains "$out" 'gate: ok'
  # a merged list that drops an omp account fails the gate
  rc=0
  out="$(CEL_QUOTA_COMPARE_MERGED='[]' bash "$CEL_ROOT/tools/quota-compare.sh" --gate 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" 'missing'
  _quota_stub_stop
  _quota_teardown
}

# CREDIT IS READ WITH THE KEY OF THE WORKSPACE THAT OWNS IT, wherever
# `cel quota` runs from. Every workspace that owns a key gets its own balance
# row.
test_credit_is_shown_for_every_workspace_that_owns_a_key() {
  _quota_setup
  _quota_manifest_stub
  unset CEL_TEST_PRESENT_KEY
  mkdir -p "$T/ws-alpha" "$T/ws-beta"
  printf 'name: alpha\nkind: personal\n' > "$T/ws-alpha/workspace.yaml"
  printf 'name: beta\nkind: personal\n' > "$T/ws-beta/workspace.yaml"
  printf 'CEL_TEST_ABSENT_KEY=fixture-beta-key\n' > "$T/ws-beta/env.local"
  printf 'workspaces:\n  alpha: {path: "%s/ws-alpha"}\n  beta: {path: "%s/ws-beta"}\n' "$T" "$T" > "$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  cat > "$T/qstub" <<'EOF2'
#!/usr/bin/env bash
printf 42
EOF2
  chmod +x "$T/qstub"; export CEL_QUOTA_STUB="$T/qstub"
  . "$CEL_ROOT/lib/quota.sh"
  cd "$T/ws-alpha"
  local js; js="$(cmd_quota --refresh --json 2>/dev/null)"
  assert_eq "$(printf '%s' "$js" | jq -r '.balances[] | select(.provider == "nokeyhere") | .workspace')" beta
  assert_eq "$(printf '%s' "$js" | jq -r '.balances[] | select(.provider == "nokeyhere") | .state')" ok
  local out; out="$(cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" beta
  case "$out" in *'nokeyhere'*'no key in this workspace'*)
    printf 'read the balance with the wrong workspace key:\n%s\n' "$out" >&2; return 1;; esac
  case "$js$out" in *fixture-beta-key*) printf 'printed a key\n' >&2; return 1;; esac
  _quota_teardown
}

# --- the login hint names the store that holds the dead credential ----------
# The orchestrators run on omp's OWN Anthropic pool, not the gateway. A
# credential omp disabled (its refresh token rejected) must name omp's login:
# `cel gateway login claude` re-logs the gateway's copy, which is fine.
test_an_omp_disabled_credential_hints_the_omp_login() {
  _quota_setup
  _omp_stub
  jq '.disabledCredentials = [{id: 10, provider: "anthropic", type: "oauth",
        cause: "oauth refresh failed: invalid_grant", email: "ana@alpha.test",
        accountId: "ant-ana", disabledAtMs: 1789975449000}]' \
    "$(fixture omp-usage.json)" > "$T/omp-usage.json"
  . "$CEL_ROOT/lib/quota.sh"
  local row; row="$(_sub_omp_rows | jq -c 'select(.label == "ana@alpha.test")')"
  assert_eq "$(printf '%s' "$row" | jq -r '.provider')" claude
  assert_eq "$(printf '%s' "$row" | jq -r '.extra.state')" needs_login
  assert_contains "$(printf '%s' "$row" | jq -r '.extra.reason')" "omp login anthropic"
  ! printf '%s' "$row" | grep -q 'cel gateway login' || { echo "omp credential sent to the gateway login"; _quota_teardown; return 1; }
  assert_contains "$(subscription_list | jq -r '.[] | select(.label == "ana@alpha.test") | .extra.reason')" "omp login anthropic"
  _quota_teardown
}

# ONE EMAIL, TWO COPIES. The gateway's copy is good but its usage could not be
# read this once; omp's own copy has lost its login. The account keeps the
# gateway's row, so it is never shown, or judged, as needing a login. A real
# omp reading still fills the gap, and an account only omp holds keeps the hint.
test_omps_lost_login_never_replaces_an_unread_gateway_account() {
  _quota_setup
  _omp_stub
  jq '.disabledCredentials = [
        {id: 10, provider: "anthropic", type: "oauth", email: "ana@alpha.test", accountId: "ant-ana"},
        {id: 11, provider: "anthropic", type: "oauth", email: "ben@alpha.test", accountId: "ant-ben"}]' \
    "$(fixture omp-usage.json)" > "$T/omp-usage.json"
  . "$CEL_ROOT/lib/quota.sh"
  _cpa_accounts() { printf 'claude\tana@alpha.test\tana@alpha.test\tx.json\n'; }
  _sub_opencode_rows() { :; }
  _sub_cliproxy_rows() {
    _cpa_unreadable_row claude ana@alpha.test ana@alpha.test
    _cpa_unreadable_row claude one@example.invalid one@example.invalid
  }
  local out; out="$(subscription_list)"
  assert_eq "$(jq -c '[.[] | select(.label == "ana@alpha.test") | [.source, .extra.state]]' <<<"$out")" '[["cliproxy","unreadable"]]' || return 1
  assert_eq "$(jq -c '[.[] | select(.provider == "claude" and .label == "one@example.invalid") | [.source, (.windows | length > 0)]]' <<<"$out")" '[["omp",true]]' || return 1
  assert_contains "$(jq -r '.[] | select(.label == "ben@alpha.test") | .extra.reason' <<<"$out")" "omp login anthropic" || return 1
  _quota_teardown
}

# ...and a credential the GATEWAY holds still says the gateway login.
test_a_gateway_disabled_credential_keeps_the_gateway_login() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  assert_contains "$(_cpa_needs_login_row claude ant-ben ben@alpha.test | jq -r '.extra.reason')" "cel gateway login claude"
  _quota_teardown
}

# --- what the usage card needs from `cel quota --json` ----------------------
# The card tags each Claude account by who runs on it and merges two
# workspaces that share one paid key into one row. Both are facts celestial
# already holds - omp's pool and the key fingerprint the balance cache is
# keyed on - so the JSON carries them rather than the dashboard guessing.
test_cel108_quota_json_names_the_orchestrator_pool_and_disabled_credentials() {
  _quota_setup
  _omp_stub
  jq '.disabledCredentials = [{provider: "anthropic", email: "ben@alpha.test", accountId: "ant-ben"}]' \
    "$T/omp-usage.json" > "$T/omp2.json" && mv "$T/omp2.json" "$T/omp-usage.json"
  _quota_manifest_stub
  . "$CEL_ROOT/lib/quota.sh"
  local js; js="$(cmd_quota --refresh --json 2>/dev/null)"
  assert_eq "$(printf '%s' "$js" | jq -r '.orch_pool.live | sort | join(",")')" \
    'one@example.invalid,three@example.invalid,two@example.invalid'
  assert_eq "$(printf '%s' "$js" | jq -r '.orch_pool.disabled | join(",")')" 'ben@alpha.test'
  assert_eq "$(printf '%s' "$js" | jq -r '.gateway | type')" 'array'
  _quota_teardown
}

test_cel108_quota_json_balances_carry_their_account_and_veto() {
  _quota_setup
  _quota_manifest_stub
  printf '#!/usr/bin/env bash\nprintf -- "-0.24"\n' > "$T/qstub"; chmod +x "$T/qstub"
  export CEL_QUOTA_STUB="$T/qstub"
  . "$CEL_ROOT/lib/quota.sh"
  local js; js="$(cmd_quota --refresh deadend --json 2>/dev/null)"
  assert_eq "$(printf '%s' "$js" | jq -r '.balances[0].vetoed')" true
  # the key's fingerprint, never the key
  assert_eq "$(printf '%s' "$js" | jq -r '.balances[0].account | length')" 12
  case "$js" in *fixture-not-a-real-key*) echo "the key leaked"; return 1;; esac
  unset CEL_QUOTA_STUB
  _quota_teardown
}

# --- pools -------------------------------------------------------------------
# `gateway.pools` groups the vault's claude accounts. A pool is its member
# accounts' windows plus the gateway's own word on which are cooling down.
# The vault lives where `cel gateway` keeps it (so `cel gateway status` and
# `cel quota` read the same files); the gateway's management listing and every
# usage read are the stub; omp answers nothing, so the vault's rows stand.
_pool_iso() { date -u -d "@$(( _POOL_NOW + $1 ))" +%Y-%m-%dT%H:%M:%SZ; } # <seconds from the box's making>
_pool_file() { # <name> <account uuid> <email> <token> [extra json]
  jq -nc --arg u "$2" --arg e "$3" --arg t "$4" --argjson x "${5:-{\}}" \
    '{type: "claude", access_token: $t, refresh_token: "fixture-pool-refresh", expire: "2099-01-01T00:00:00Z",
      account_uuid: $u, account: {email_address: $e, uuid: $u}} + $x' > "$CEL_GATEWAY_STATE/auth/$1"
  printf '%s\n' "$4" >> "$T/fresh"
}
_pool_claude() { # <token> <5h-pct> <5h reset, seconds from now> [7d-pct]
  printf '%s 200 %s\n' "$1" "$(jq -nc --argjson a "$2" --arg r "$(_pool_iso "$3")" --argjson b "${4:-41}" --arg w "$(_pool_iso 432000)" \
    '{five_hour: {utilization: $a, resets_at: $r}, seven_day: {utilization: $b, resets_at: $w}}')" >> "$T/codes"
}
_pool_box() { # [pools: yes|no]
  _quota_setup
  _POOL_NOW="$(date +%s)"
  # the codex reset is absolute, so two reads a second apart say the same
  _cpa_stub_server "$(_cpa_claude_body)" \
    "$(jq -nc --arg a "$(_pool_iso 1800)" --arg b "$(_pool_iso 200000)" \
       '{rate_limits: {primary: {used_percent: 9, window_minutes: 300, resets_at: $a},
                       secondary: {used_percent: 62, window_minutes: 10080, resets_at: $b}}}')" \
    "$(_cpa_opencode_body)" || return 1
  _quota_manifest_stub
  printf '#!/usr/bin/env bash\nprintf 42\n' > "$T/qstub"; chmod +x "$T/qstub"; export CEL_QUOTA_STUB="$T/qstub"
  mkdir -p "$T/bin" "$T/rex"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/omp"
  # herdr answers the roster in $T/roster.json and logs that it was asked
  cat > "$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/herdr.log"
cat "$T/roster.json" 2>/dev/null || { echo '{"error":{"code":"boom"}}'; exit 1; }
EOF
  chmod +x "$T/bin/omp" "$T/bin/herdr"
  export PATH="$T/bin:$PATH" CEL_REX_STATE="$T/rex"
  export CEL_GATEWAY_STATE="$T/gw" CEL_CONFIG_FILE="$T/config.yaml" CEL_CPA_GATEWAY_URL="http://127.0.0.1:$(cat "$T/port")"
  unset CEL_CPA_AUTH_DIR
  mkdir -p "$CEL_GATEWAY_STATE/auth"; chmod 700 "$CEL_GATEWAY_STATE" "$CEL_GATEWAY_STATE/auth"
  printf 'fixture-mgmt-secret\n' > "$CEL_GATEWAY_STATE/management-key"; chmod 600 "$CEL_GATEWAY_STATE/management-key"
  : > "$T/fresh"; : > "$T/codes"
  _pool_file claude-c0ffee11-one@example.com.json uuid-one one@example.com fixture-pool-one
  _pool_file claude-c0ffee11-two@example.com.json uuid-two two@example.com fixture-pool-two '{"disabled": true}'
  _pool_file claude-d00d0001-three@example.com.json uuid-three three@example.com fixture-pool-three
  jq -nc '{type: "codex", access_token: "fixture-pool-four", expire: "2099-01-01T00:00:00Z", account_id: "acct-four",
    email: "four@example.com", account: {email_address: "four@example.com", uuid: "cx-four"}}' \
    > "$CEL_GATEWAY_STATE/auth/codex-9f8e7d6c-four@example.com-plus.json"
  printf 'fixture-pool-four\n' >> "$T/fresh"
  chmod 600 "$CEL_GATEWAY_STATE/auth"/*.json
  ONE="$(printf uuid-one | sha256sum | cut -c1-6)"; TWO="$(printf uuid-two | sha256sum | cut -c1-6)"
  THREE="$(printf uuid-three | sha256sum | cut -c1-6)"
  # one has room; two is disabled; three's five hours are spent and the
  # gateway has it cooling for the next hour
  _pool_claude fixture-pool-one 87 7200
  _pool_claude fixture-pool-two 10 7200
  _pool_claude fixture-pool-three 100 7200 50
  jq -nc --arg r "$(_pool_iso 3600)" '{files: [
    {name: "claude-c0ffee11-one@example.com.json", status: "active", unavailable: false, access_token: "fixture-gw-leak"},
    {name: "claude-c0ffee11-two@example.com.json", status: "disabled", unavailable: false},
    {name: "claude-d00d0001-three@example.com.json", status: "error", status_message: "rate limited",
     unavailable: true, next_retry_after: $r},
    {name: "codex-9f8e7d6c-four@example.com-plus.json", status: "active", unavailable: false}]}' > "$T/auth-files.json"
  if [ "${1:-yes}" = yes ]; then
    printf 'gateway:\n  pools:\n    work: { accounts: [%s, %s] }\n    personal: { accounts: [%s] }\n  default_pool: work\n  default_overflow: personal\n' \
      "$ONE" "$TWO" "$THREE" > "$CEL_CONFIG_FILE"
  else
    printf 'gateway:\n  port: 8317\n' > "$CEL_CONFIG_FILE"
  fi
  . "$CEL_ROOT/lib/quota.sh"
}
_pool_teardown() {
  unset CEL_GATEWAY_STATE CEL_CONFIG_FILE CEL_CPA_GATEWAY_URL CEL_REX_STATE CEL_QUOTA_STUB
  _quota_stub_stop
  _quota_teardown
}

test_quota_groups_vault_accounts_by_pool_with_cooling() {
  _pool_box || { _pool_teardown; return 1; }
  local js out work personal
  js="$(COLUMNS=120 cmd_quota --refresh --json 2>/dev/null)"
  assert_eq "$(jq -c '[.pools[].name]' <<<"$js")" '["work","personal"]' || { _pool_teardown; return 1; }
  work="$(jq -c '.pools[] | select(.name == "work")' <<<"$js")"
  personal="$(jq -c '.pools[] | select(.name == "personal")' <<<"$js")"
  # work: two accounts, the disabled one named; one with room, so it serves
  assert_eq "$(jq -c '[.total, .usable, .state, .full, .default, .overflow]' <<<"$work")" '[2,1,"free",false,true,"personal"]'
  assert_eq "$(jq -c '.unusable' <<<"$work")" "[{\"account\":\"$TWO\",\"why\":\"disabled\"}]"
  assert_eq "$(jq -c '.tightest | [.account, .name, .used_pct]' <<<"$work")" "[\"$ONE\",\"5h\",87]"
  assert_eq "$(jq -c '[.cooling, .cooling_unknown]' <<<"$work")" '[[],[]]'
  # personal: its one account is spent and cooling, so the pool is full and
  # comes back when the later of the two is over - the window's reset
  assert_eq "$(jq -c '[.state, .full, .resets_at]' <<<"$personal")" "[\"full\",true,\"$(_pool_iso 7200)\"]"
  assert_eq "$(jq -c '.cooling' <<<"$personal")" "[{\"account\":\"$THREE\",\"until\":\"$(_pool_iso 3600)\"}]"
  assert_eq "$(jq -r '.out[0].why' <<<"$personal")" '5h 100%, cooling'
  # each vault row names its pool; the codex account is in none
  assert_eq "$(jq -r '.subscriptions[] | select(.label == "one@example.com") | .pool' <<<"$js")" work
  assert_eq "$(jq -r '.subscriptions[] | select(.label == "three@example.com") | .pool' <<<"$js")" personal
  assert_eq "$(jq -c '.subscriptions[] | select(.provider == "codex") | [has("pool"), .pool]' <<<"$js")" '[true,null]'
  # no overflow log, so not a word about overflow
  assert_eq "$(jq '[.pools[] | select(has("overflow_today"))] | length' <<<"$js")" 0
  case "$(jq -c .pools <<<"$js")" in *@*) echo "the pools named an email"; _pool_teardown; return 1 ;; esac
  out="$(COLUMNS=120 cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" "SUBSCRIPTION ACCOUNT                  POOL       WINDOWS"
  assert_contains "$(grep 'one@example.com' <<<"$out")" " work "
  local wl pl
  wl="$(grep '^  work ' <<<"$out")"; pl="$(grep '^  personal ' <<<"$out")"
  assert_contains "$wl" "1 of 2 usable ($TWO disabled)"
  assert_contains "$wl" "tightest 5h 87% ($ONE)"
  assert_contains "$wl" "cooling none"
  assert_contains "$wl" "overflow -> personal"
  assert_contains "$pl" "FULL until $(sub_reset_human "$(_pool_iso 7200)")"
  assert_contains "$pl" "cooling $THREE until $(sub_reset_human "$(_pool_iso 3600)")"
  case "$out" in *today*) echo "overflow was counted with no overflow log"; _pool_teardown; return 1 ;; esac
  case "$js$out" in *fixture-pool-*|*fixture-gw-leak*|*fixture-mgmt-secret*)
    echo "a secret was printed"; _pool_teardown; return 1 ;; esac
  _pool_teardown
}

# Overflow is the door's to record. Only today's episodes - a refusal that
# sent a session to the other pool - are counted; a line that is not JSON,
# yesterday's and a session going home are not.
test_quota_counts_overflow_only_from_the_overflow_log() {
  _pool_box || { _pool_teardown; return 1; }
  # one pinned instant for both sides: the records are stamped from it and the count reads "today" from it, so a
  # midnight between the write and the read cannot move a record out of today
  local CEL_QUOTA_NOW; CEL_QUOTA_NOW="$(date +%s)"
  local f="$CEL_GATEWAY_STATE/overflow.jsonl" now y day0
  day0="$(date -d "@$CEL_QUOTA_NOW" +%F) 00:00"
  now="$(date -u -d "@$CEL_QUOTA_NOW" +%Y-%m-%dT%H:%M:%SZ)"
  y="$(date -u -d "@$(( $(date -d "$day0" +%s) - 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  {
    jq -nc --arg a "$y" '{at: $a, session: "widget-orch", model: "work/claude-opus-5-5", from: "work", to: "personal", reason: "model_cooldown"}'
    printf 'not json\n'
  } > "$f"
  local out; out="$(COLUMNS=120 cmd_quota --refresh 2>/dev/null)"
  assert_contains "$(grep '^  personal ' <<<"$out")" "served work's overflow 0 times today"
  assert_contains "$(grep '^  work ' <<<"$out")" "overflowed to personal 0 times today"
  {
    jq -nc --arg a "$now" '{at: $a, session: "widget-orch", model: "work/claude-opus-5-5", from: "work", to: "personal", reason: "model_cooldown", from_reset_seconds: 600}'
    jq -nc --arg a "$now" '{at: $a, session: "gadget-orch", model: "work/claude-opus-5-5", from: "work", to: "personal", reason: "unusable"}'
    jq -nc --arg a "$now" '{at: $a, session: "widget-orch", model: "work/claude-opus-5-5", from: "personal", to: "work", reason: "recovered"}'
  } >> "$f"
  out="$(COLUMNS=120 cmd_quota --refresh 2>/dev/null)"
  assert_contains "$(grep '^  personal ' <<<"$out")" "served work's overflow 2 times today"
  assert_contains "$(grep '^  work ' <<<"$out")" "overflowed to personal 2 times today"
  assert_eq "$(cmd_quota --refresh --json 2>/dev/null | jq -c '[.pools[] | .overflow_today]')" \
    '[{"served":{},"sent":{"personal":2}},{"served":{"work":2},"sent":{}}]'
  _pool_teardown
}

# NOT IN A POOL: a host Claude Code launch without a gateway route
# is marked, even alongside other runtimes. An agent
# in a sandbox is not on this box's login. A roster that cannot be read is
# unknown, never "none".
test_quota_marks_claude_code_agents_as_not_in_a_pool() {
  _pool_box || { _pool_teardown; return 1; }
  export CEL_PROC_DIR="$T/proc"; mkdir -p "$CEL_PROC_DIR"
  _gwc_claude 7001 "$T/folder-own" "" "claude-opus-5-5"
  jq -nc '{result: {agents: [
    {name: "widget-lead", agent: "claude", pid: 7001, pane_id: "w:1", agent_status: "idle"},
    {name: "gadget-orch", agent: "omp", pane_id: "w:2", agent_status: "working"},
    {name: "gizmo-orch", agent: "claude", sandbox: "sb-1", pane_id: "w:3"},
    {name: "sprocket-orch", agent: "pi", pane_id: "w:4"}]}}' > "$T/roster.json"
  local out js
  out="$(COLUMNS=120 cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" "not in a pool: widget-lead - Claude Code on this box's own Claude login, outside the gateway"
  case "$(grep 'not in a pool' <<<"$out")" in *gadget*|*gizmo*|*sprocket*) echo "an agent that is no Claude Code on this box was marked"; _pool_teardown; return 1 ;; esac
  js="$(cmd_quota --refresh --json 2>/dev/null)"
  assert_eq "$(jq -c '.agents_not_in_a_pool' <<<"$js")" '[{"name":"widget-lead","runtime":"claude"}]'
  rm -f "$T/roster.json"
  assert_contains "$(COLUMNS=120 cmd_quota --refresh 2>/dev/null)" "not in a pool: unknown - the agent list could not be read"
  assert_eq "$(cmd_quota --refresh --json 2>/dev/null | jq -c '.agents_not_in_a_pool')" null
  # no pools set: nobody is marked, and the roster is not even read
  printf 'gateway:\n  port: 8317\n' > "$CEL_CONFIG_FILE"; rm -f "$T/herdr.log"
  out="$(COLUMNS=120 cmd_quota --refresh 2>/dev/null; cmd_quota --refresh --json 2>/dev/null)"
  case "$out" in *'not in a pool'*|*agents_not_in_a_pool*) echo "agents were marked with no pools set"; _pool_teardown; return 1 ;; esac
  [ ! -e "$T/herdr.log" ] || { echo "the roster was read with no pools set"; _pool_teardown; return 1; }
  _pool_teardown
}

test_quota_groups_claude_code_by_the_launched_gateway_model() {
  _pool_box || { _pool_teardown; return 1; }
  printf '{}' > "$CEL_GATEWAY_STATE/pools-applied.json"
  export CEL_PROC_DIR="$T/proc"; mkdir -p "$CEL_PROC_DIR"
  _gwc_claude 7101 "$T/folder-lead" "" "personal/claude-opus-5-5" "ANTHROPIC_BASE_URL=$(gateway_url)"
  _gwc_claude 7102 "$T/folder-gadget" "" "work/claude-sonnet-5-5" "ANTHROPIC_BASE_URL=$(gateway_url)"
  jq -nc '{result: {agents: [
    {name:"widget-lead", agent:"claude", pid: 7101, gateway_model:"personal/claude-opus-5-5"},
    {name:"gadget-orch", agent:"claude", pid: 7102, gateway_model:"work/claude-sonnet-5-5"}]}}' > "$T/roster.json"
  local out js
  js="$(cmd_quota --refresh --json 2>/dev/null)"
  assert_eq "$(jq -c '.agents_not_in_a_pool' <<<"$js")" '[]' &&
    assert_eq "$(jq -c '[.gateway_claude_agents[] | [.name,.pool]]' <<<"$js")" '[["gadget-orch","work"],["widget-lead","personal"]]' || { _pool_teardown; return 1; }
  out="$(COLUMNS=120 cmd_quota 2>/dev/null)"
  assert_contains "$out" 'Claude Code (personal): widget-lead' &&
    assert_contains "$out" 'Claude Code (work): gadget-orch' &&
    assert_contains "$out" 'not in a pool: no agent' || { echo "$out"; _pool_teardown; return 1; }
  _pool_teardown
}

# Set is not applied: until `cel gateway pools --apply` the gateway serves
# every account to every agent, so the POOL section is a preview and says so
# - and pools_applied says it in the JSON. Applied, the line goes.
test_quota_says_pools_are_set_but_not_applied_until_they_are() {
  _pool_box || { _pool_teardown; return 1; }
  local note="  pools are set but not applied - the gateway still serves every account to every agent (cel gateway pools --apply)"
  local out; out="$(COLUMNS=120 cmd_quota --refresh 2>/dev/null)"
  assert_contains "$out" "$note"
  assert_contains "$out" "  POOL       ACCOUNTS               STATE"
  assert_eq "$(cmd_quota --refresh --json 2>/dev/null | jq -c '[.pools_applied, (.pools | length)]')" '[false,2]'
  printf '{}' > "$CEL_GATEWAY_STATE/pools-applied.json"
  out="$(COLUMNS=120 cmd_quota --refresh 2>/dev/null)"
  case "$out" in *'not applied'*) echo "applied pools were called not applied"; _pool_teardown; return 1 ;; esac
  assert_contains "$out" "  POOL       ACCOUNTS               STATE"
  assert_eq "$(cmd_quota --refresh --json 2>/dev/null | jq -c '.pools_applied')" true
  _pool_teardown
}

# NO POOLS, NOTHING CHANGES: with no `gateway.pools`, `cel quota` and `cel
# quota --json` are byte for byte what they were before this report existed
# (the commit this pins - the gateway pools before it, applied or not, did
# not change `cel quota` - run from its own tree on the same box), and
# nothing new is asked - not the gateway, not the roster. Re-pin when the
# output changes on purpose.
_QUOTA_PRE_POOLS=eeb77ae26f0aa1cbb3dad962e89cf14b350533c7
test_quota_without_pools_reads_byte_for_byte_as_before_pools() {
  _pool_box no || { _pool_teardown; return 1; }
  git -C "$CEL_ROOT" cat-file -e "$_QUOTA_PRE_POOLS^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$_QUOTA_PRE_POOLS" 2>/dev/null || true
  mkdir -p "$T/old"
  git -C "$CEL_ROOT" archive "$_QUOTA_PRE_POOLS" lib agents.yaml | tar -x -C "$T/old" || { _pool_teardown; return 1; }
  jq -nc '{result: {agents: [{name: "widget-lead", agent: "claude", pane_id: "w:1"}]}}' > "$T/roster.json"
  local side
  for side in old new; do
    rm -f "$T/hits"
    # THE NEW SIDE READS FIRST: its answer is the reading, and `--refresh` takes it.
    # The pre-pools archive has no reading, so it is asked as it always was.
    local qa=""; [ "$side" = new ] && qa="--refresh"
    CEL_ROOT="$([ "$side" = old ] && printf '%s' "$T/old" || printf '%s' "$CEL_ROOT")" CEL_CACHE="$T/cache-$side" COLUMNS=120 QA="$qa" \
      /bin/bash -c '. "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/quota.sh"; cmd_quota $QA; printf "== json\n"; cmd_quota $QA --json | jq -S "del(.reading)"' \
      > "$T/$side.out" 2> "$T/$side.err"
    # what this change adds to the human answer is dropped from the comparison: the
    # reading's age, the renewal line and the time left in a window's reset
    sed -E -e '/^  read .* ago/d' -e '/plan renewal not known/d' -e 's/, (in (under a minute|[0-9]+ min|[0-9]+h [0-9]+m|[0-9]+d [0-9]+h)|now)\)/)/g' \
      "$T/$side.out" > "$T/$side.norm"
    mv "$T/$side.norm" "$T/$side.out"
    # what was asked of the providers and the gateway; a stray probe of the
    # stub's port by anything else on the box is not cel quota's
    grep -E '^[A-Z]+ /(api|backend-api|zen|v0|oauth)/' "$T/hits" 2>/dev/null | sort > "$T/$side.hits" || :
  done
  assert_contains "$(cat "$T/new.out")" "one@example.com" || { _pool_teardown; return 1; }
  diff -u "$T/old.out" "$T/new.out" || { echo "cel quota with no pools differs from before pools"; _pool_teardown; return 1; }
  diff -u "$T/old.err" "$T/new.err" || { echo "cel quota with no pools says something new on stderr"; _pool_teardown; return 1; }
  diff -u "$T/old.hits" "$T/new.hits" || { echo "cel quota with no pools asked something new"; _pool_teardown; return 1; }
  if grep -q '/v0/management' "$T/new.hits"; then echo "the gateway was asked with no pools set"; _pool_teardown; return 1; fi
  [ ! -e "$T/herdr.log" ] || { echo "the roster was read with no pools set"; _pool_teardown; return 1; }
  _pool_teardown
}

# --- the cached answer -------------------------------------------------------
#
# `cel quota` answers from the reading the last refresh published. It asks no
# provider and runs no omp. A reading older than a minute starts one background
# read, the only thing that spends provider calls; `--refresh` waits for a read,
# and `--cached` never starts one.

# Waits until no read holds the refresh lock. The caller clears any delay first.
_quota_wait_refresh() {
  local i=0 lock
  lock="$(_sub_cache_dir)/quota-refresh.lock"
  while [ "$i" -lt 800 ] && [ -e "$lock" ] && _quota_refreshing; do sleep 0.05; i=$((i + 1)); done
}

# Waits until a reading newer than <epoch> is published, then until no read
# holds the lock: a background read can start a moment after the ask that
# began it, so the lock alone is not the end of it.
_quota_wait_reading_after() {
  local i=0 at
  while [ "$i" -lt 800 ]; do
    at="$(jq -r '.at // 0' "$CEL_CACHE/quota-reading.json" 2>/dev/null || echo 0)"
    [ "$at" -gt "$1" ] 2>/dev/null && break
    sleep 0.05; i=$((i + 1))
  done
  _quota_wait_refresh
}

# A SLOW PROVIDER DOES NOT DELAY THE ANSWER. The reading is due, so one read
# starts behind the answer, and every provider now takes six seconds to answer.
test_the_cached_answer_does_not_wait_for_a_slow_provider() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  cmd_quota --refresh >/dev/null 2>&1
  printf '%s' 6000 > "$T/delay"
  jq '.at = 1000' "$CEL_CACHE/quota-reading.json" > "$T/reading.json"
  mv "$T/reading.json" "$CEL_CACHE/quota-reading.json"
  local t0 t1 out ms
  t0="$(date +%s%N)"
  out="$(cmd_quota --json 2>/dev/null)"
  t1="$(date +%s%N)"
  ms=$(( (t1 - t0) / 1000000 ))
  printf '%s' 0 > "$T/delay"
  _quota_wait_reading_after 1000
  _quota_stub_stop
  _quota_teardown
  [ "$ms" -lt 4000 ] || { printf 'the cached answer took %s ms, waiting on a provider\n' "$ms" >&2; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r '[.subscriptions[].windows[].used_pct | floor] | sort | join(",")')" '9,16,41,62'
}

# `quota_pools --cached` IS A PURE READ. With no reading stored and the stub up, a
# read started by this answer would reach the stub; none starts. The steward's
# refresh is its own act (steward.test.sh): the pool answer never seeds the reading.
# The wait is the negative's own: a detached read would have started and reached
# the stub well within it on any box this suite runs on.
test_quota_pools_cached_is_a_pure_read_and_starts_no_reading() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  quota_pools --cached </dev/null >/dev/null 2>&1
  sleep 2
  _quota_stub_stop
  assert_eq "$([ -e "$CEL_CACHE/quota-reading.json" ] && echo yes || echo no)" no
  assert_eq "$([ -e "$T/hits" ] && echo yes || echo no)" no
  _quota_teardown
}

# THE CACHED ANSWER ASKS NOBODY. Once a read has answered, `--cached` is served
# from it: no provider is called and omp is not run.
test_the_cached_answer_asks_no_provider_and_runs_no_omp() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  _omp_stub
  printf '#!/usr/bin/env bash\nprintf call >> %s\ncat %s\n' "$T/omp-calls" "$T/omp-usage.json" > "$T/bin/omp"
  . "$CEL_ROOT/lib/quota.sh"
  local fresh hits omp out
  fresh="$(cmd_quota --refresh --json 2>/dev/null | jq -c '.subscriptions')"
  hits="$(cat "$T/hits" 2>/dev/null | wc -l)"
  omp="$(cat "$T/omp-calls" 2>/dev/null | wc -l)"
  out="$(cmd_quota --json --cached 2>/dev/null)"
  _quota_stub_stop
  assert_eq "$(cat "$T/hits" 2>/dev/null | wc -l)" "$hits"
  assert_eq "$(cat "$T/omp-calls" 2>/dev/null | wc -l)" "$omp"
  assert_eq "$(printf '%s' "$out" | jq -c '.subscriptions')" "$fresh"
  _quota_teardown
}

# THE ANSWER SAYS HOW OLD ITS READING IS, in words and in seconds.
test_the_cached_answer_says_how_old_its_reading_is() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  cmd_quota --refresh >/dev/null 2>&1
  local out js
  out="$(cmd_quota --cached 2>/dev/null)"
  js="$(cmd_quota --json --cached 2>/dev/null)"
  _quota_stub_stop
  _quota_teardown
  assert_contains "$out" 'read '
  assert_contains "$out" ' ago'
  assert_eq "$(printf '%s' "$js" | jq -r '.reading.age_s < 60')" true
}

# NO READING YET IS SAID, NOT SHOWN AS AN EMPTY LIST. Nothing has read the
# providers on this box, so the cached answer says so and asks nobody.
test_the_cached_answer_before_any_reading_says_so_and_asks_nobody() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local out js hits
  out="$(cmd_quota --cached 2>/dev/null)"
  js="$(cmd_quota --json --cached 2>/dev/null)"
  hits="$(cat "$T/hits" 2>/dev/null | wc -l)"
  _quota_stub_stop
  _quota_teardown
  assert_contains "$out" 'no reading yet'
  assert_eq "$(printf '%s' "$js" | jq -c '[.reading.at, .subscriptions]')" '[null,[]]'
  assert_eq "$hits" 0
}

# A REFRESH THAT FAILS KEEPS THE LAST GOOD READING, WITH ITS AGE, AND SAYS SO IN
# CEL'S WORDS. The provider goes down after a good read: the windows stay on the
# row as last known, the account goes on as it was, a line says the refresh failed
# and why, and the next good read clears it.
test_a_failing_refresh_keeps_the_last_good_reading_and_says_so() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  cmd_quota --refresh >/dev/null 2>&1
  printf '%s' 503 > "$T/fail"
  local js out claude
  js="$(cmd_quota --refresh --json 2>/dev/null)"
  out="$(cmd_quota --cached 2>/dev/null)"
  claude="$(printf '%s' "$js" | jq -c '[.subscriptions[] | select(.provider == "claude")] | first')"
  assert_eq "$(printf '%s' "$claude" | jq -r '.extra.state + " | " + .extra.failed.why')" "disabled | it answered HTTP 503"
  assert_eq "$(printf '%s' "$claude" | jq -r '[.windows[] | select(.name == "5h") | .used_pct | floor] | first')" 16
  assert_eq "$(printf '%s' "$claude" | jq -r '[.windows[] | select(.name == "5h") | .stale] | first')" true
  ! grep -q unreadable <<<"$out" || { printf 'one failed read made the account look broken\n%s\n' "$out"; return 1; }
  assert_contains "$out" 'refresh failed, it answered HTTP 503 - the windows above are the last good reading'
  assert_contains "$out" 'last good reading'
  rm -f "$T/fail"
  js="$(cmd_quota --refresh --json 2>/dev/null)"
  _quota_stub_stop
  _quota_teardown
  assert_eq "$(printf '%s' "$js" | jq -r '[.subscriptions[] | select(.provider == "claude") | .extra.state] | first')" disabled
}

# EACH WINDOW SHOWS ITS RESET AS A LOCAL TIME AND AS TIME LEFT.
test_each_window_shows_its_reset_as_local_time_and_time_left() {
  _quota_setup
  local at body out
  # half a minute past a whole one, as above: at 8100 it read "2h 15m" whenever the answer came within the same second
  at="$(date -u -d "@$(( $(date +%s) + 8070 ))" +%Y-%m-%dT%H:%M:%SZ)"
  body="$(jq -nc --arg r "$at" '{five_hour: {utilization: 16.0, resets_at: $r}, seven_day: {utilization: 41.0, resets_at: $r}, extra_usage: {disabled_reason: "out_of_credits"}, limits: []}')"
  _quota_stub_server "$body" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  out="$(cmd_quota --refresh 2>/dev/null)"
  _quota_stub_stop
  _quota_teardown
  assert_contains "$out" "5h 16% (resets $(date -d "$at" +%H:%M), in 2h 14m)"
}

# THE PLAN'S RENEWAL IS SAID TO BE UNKNOWN: no provider this box reads gives a
# renewal date, so every account says so.
test_the_plan_renewal_is_not_known_where_no_provider_gives_one() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  local out
  out="$(cmd_quota --refresh 2>/dev/null)"
  _quota_stub_stop
  _quota_teardown
  assert_eq "$(printf '%s\n' "$out" | grep -c 'plan renewal not known')" 2
}

# `--cached` IS A FLAG, NEVER A PROVIDER NAME. Read as a provider it put a
# balance row for a provider called "--cached" into the answer.
test_cached_is_a_flag_and_never_a_provider_name() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  cmd_quota --refresh >/dev/null 2>&1
  local js
  js="$(cmd_quota --json --cached 2>/dev/null)"
  _quota_stub_stop
  _quota_teardown
  assert_eq "$(printf '%s' "$js" | jq -c '[.balances[].provider | select(. == "--cached")] | length')" 0
}

# A DUE READING STARTS ONE BACKGROUND READ, AND A SECOND ASK WHILE IT RUNS
# STARTS NO OTHER: the provider is hit once per window, as one whole read.
test_a_due_reading_starts_one_background_read_and_no_second_one() {
  _quota_setup
  _quota_stub_server "$(_claude_body)" "$(_codex_body)"
  . "$CEL_ROOT/lib/quota.sh"
  cmd_quota --refresh >/dev/null 2>&1
  : > "$T/hits"
  cmd_quota --refresh >/dev/null 2>&1
  local per n
  per="$(wc -l < "$T/hits")"
  jq '.at = 1000' "$CEL_CACHE/quota-reading.json" > "$T/reading.json"
  mv "$T/reading.json" "$CEL_CACHE/quota-reading.json"
  : > "$T/hits"
  printf '%s' 1500 > "$T/delay"
  cmd_quota --json >/dev/null 2>&1
  cmd_quota --json >/dev/null 2>&1
  printf '%s' 0 > "$T/delay"
  _quota_wait_reading_after 1000
  n="$(wc -l < "$T/hits")"
  _quota_stub_stop
  _quota_teardown
  assert_eq "$n" "$per"
}

# --- THE HUMAN ANSWER, WORD FOR WORD ----------------------------------------
#
# `cel quota` as text draws one reading: its rows, windows, pools, balances and
# agents line. These tests pin the words it draws, byte for byte, at two
# terminal widths, so a change to HOW the answer is drawn has to leave every
# word where it was. The reading is a fixture on a fixed clock.
#
# THE CLOCK IS FIXED. The answer asks the clock with `date +%s` and nothing else,
# so a PATH shim answers that one call with _TEXT_NOW and passes every other
# date call through. Each reset is placed relative to _TEXT_NOW, so "in 2h 15m"
# reads the same on every run. A reset that has passed is dated 2020, which the
# box's own clock (the subscription rows' now) reads as passed as well.
_TEXT_NOW=1900000000
_TEXT_PASSED=2020-01-01T00:00:00Z

# The shim: `date +%s` is the fixed clock; every other date call is the real one.
_text_shim() { # <dir>
  local real; real="$(command -v date)"
  mkdir -p "$1"
  cat > "$1/date" <<EOF
#!/bin/bash
if [ "\$#" -eq 1 ] && [ "\$1" = +%s ]; then printf '%s\n' $_TEXT_NOW; exit 0; fi
exec $real "\$@"
EOF
  chmod +x "$1/date"
}

# A stored reading, as quota_refresh_now publishes it, on the fixed clock.
# <pools yes|no> <failed yes|no> <agents: a JSON array, or null>
_text_reading() {
  jq -nc --argjson now "$_TEXT_NOW" --arg passed "$_TEXT_PASSED" \
    --arg pools "$1" --arg failed "$2" --argjson agents "$3" '
    def at($s): ($now + $s) | strftime("%Y-%m-%dT%H:%M:%SZ");
    def pool($p): if $pools == "yes" then {pool: $p} else {} end;
    def view: {applied: false, faults: 1,
      keys: {"claude|alpha@example.com": "work", "claude|beta@example.com": "personal"},
      pools: [
        {name: "work", default: true, overflow: "personal", total: 2, usable: 1, state: "free", full: false,
         resets_at: null, tightest: {name: "5h", scope: null, used_pct: 16, resets_at: at(8100), last_known: false, account: "uuid-alpha"},
         cooling: [], cooling_unknown: [], unusable: [{account: "uuid-delta", why: "disabled"}], out: [],
         accounts: [{id: "uuid-alpha"}, {id: "uuid-delta"}], overflow_today: {served: {}, sent: {personal: 1}}},
        {name: "personal", default: false, overflow: null, total: 2, usable: 1, state: "full", full: true,
         resets_at: at(7200), tightest: {name: "5h", scope: null, used_pct: 100, resets_at: at(7200), last_known: false, account: "uuid-beta"},
         cooling: [{account: "uuid-beta", until: at(3600)}], cooling_unknown: ["uuid-zeta"],
         unusable: [{account: "uuid-zeta", why: "needs login"}], out: [{account: "uuid-beta", why: "5h 100%, cooling"}],
         accounts: [{id: "uuid-beta"}, {id: "uuid-zeta"}], overflow_today: {served: {work: 2}, sent: {}}},
        {name: "spare", default: false, overflow: null, total: 1, usable: 0, state: "full", full: true,
         resets_at: null, tightest: null, cooling: [], cooling_unknown: [],
         unusable: [{account: "uuid-omega", why: "disabled"}], out: [], accounts: [{id: "uuid-omega"}]}]};
    def subs: [
      {provider: "claude", account: "uuid-alpha", label: "alpha@example.com", source: "omp",
       extra: {state: "enabled", reason: ""},
       windows: [{name: "5h", used_pct: 16, resets_at: at(8100), scope: null},
                 {name: "7d", used_pct: 41, resets_at: at(200000), scope: null},
                 {name: "7d", used_pct: 75, resets_at: at(200000), scope: "Fable"}]} + pool("work"),
      {provider: "claude", account: "uuid-beta", label: "beta@example.com", source: "omp",
       extra: {state: "disabled", reason: "out_of_credits"},
       windows: [{name: "5h", used_pct: 100, resets_at: $passed, scope: null},
                 {name: "7d", used_pct: 100, resets_at: at(500000), scope: null, stale: true, read_at: at(-3600)}]} + pool("personal"),
      {provider: "codex", account: "acct-gamma", label: "gamma", source: "omp",
       extra: {state: "unreadable", reason: "the usage endpoint could not be read - not signed in here, or it is down"},
       windows: [{name: "5h", used_pct: 9, resets_at: at(1800), scope: null, stale: true, read_at: at(-300)},
                 {name: "7d", used_pct: 62, resets_at: at(200000), scope: null, stale: true, read_at: at(-300)}]}
        + (if $pools == "yes" then {pool: null} else {} end),
      {provider: "claude", account: "uuid-delta", label: "delta@example.com", source: "cliproxy",
       extra: {state: "needs_login", reason: "sign in again: cel gateway login anthropic"}, windows: []}];
    def bal: [
      {provider: "openrouter", workspace: "alpha", remaining: "12.345", unit: "usd", floor: "2", state: "ok", vetoed: false, account: "sha-a"},
      {provider: "openrouter", workspace: "beta", remaining: "1.5", unit: "usd", floor: "2", state: "ok", vetoed: true, account: "sha-b"},
      {provider: "deepseek", workspace: "gamma", remaining: "unknown", unit: "usd", floor: "2", state: "no_key", vetoed: false, account: ""},
      {provider: "deepseek", workspace: "delta", remaining: "unknown", unit: "", floor: "", state: "unknown", vetoed: false, account: ""}];
    {at: ($now - 125),
     failed: (if $failed == "yes" then {at: ($now - 60), why: "the providers could not be read - the last good reading is kept"} else null end),
     pool_view: (if $pools == "yes" then view else null end),
     doc: ({subscriptions: subs, balances: bal, orch_pool: {live: [], disabled: []}, gateway: []}
       + (if $pools == "yes" then {pools: view.pools, pools_applied: false, agents_not_in_a_pool: $agents} else {} end))}'
}

# The answer as `cel quota --cached` draws it, on the fixed clock.
# <reading> <columns> [provider]
_text_answer() {
  mkdir -p "$CEL_CACHE"
  printf '%s' "$1" > "$CEL_CACHE/quota-reading.json"
  _text_shim "$T/clock"
  ( export PATH="$T/clock:$PATH" TZ=Asia/Kolkata LC_ALL=C; COLUMNS="$2"; cmd_quota ${3:-} --cached 2>/dev/null )
}

# A pool whose accounts cannot be read is not "FULL": the answer says the sign-in could not be read, and launches still go.
test_the_human_answer_says_a_pool_whose_sign_in_could_not_be_read_is_not_full() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local r agents out
  agents='[{"name":"widget-lead","runtime":"claude"},{"name":"gizmo-orch","runtime":"claude"}]'
  r="$(_text_reading yes yes "$agents")"
  r="$(printf '%s' "$r" | jq -c 'walk(if type == "object" and .name == "spare" and has("unusable") then .unusable = [{account: "uuid-omega", why: "sign-in could not be read"}] else . end)')"
  out="$(_text_answer "$r" 120)"
  local line; line="$(grep '^  spare ' <<<"$out")"
  assert_contains "$line" "sign-in could not be read" || { printf '%s\n' "$out"; _quota_teardown; return 1; }
  case "$line" in *"FULL - no usable account"*) echo "the pool is still called FULL: $line"; _quota_teardown; return 1 ;; esac
  _quota_teardown
}

# THE WORDS OF THE WHOLE ANSWER, AT TWO WIDTHS. One reading holds every kind of
# line the answer draws: a window whose reset has passed, a last-known window, a
# read that failed, a row that needs a login, a row in no pool, a full pool, a
# free pool, a pool with no usable account, cooling with and without a time,
# overflow both ways, balances that are ok, vetoed and unknown, and the agents.
# At 120 columns the windows carry their bars; at 80 they do not.
test_the_human_answer_says_its_words_as_today_at_two_widths() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local r agents out want
  agents='[{"name":"widget-lead","runtime":"claude"},{"name":"gizmo-orch","runtime":"claude"}]'
  r="$(_text_reading yes yes "$agents")"
  out="$(_text_answer "$r" 120)"
  want="$(cat <<'EOF'
  read 2 min ago
  the last read failed: the providers could not be read - the last good reading is kept - the readings below are the last good ones
  SUBSCRIPTION ACCOUNT                  POOL       WINDOWS
  claude       alpha@example.com        work       5h █░░░░░░░░░ 16% (resets 01:31, in 2h 15m)   7d ████░░░░░░ 41% (resets Wed 06:50, in 2d 7h)   7d Fable ███████░░░ 75% (resets Wed 06:50, in 2d 7h)   
               plan renewal not known
  claude       beta@example.com         personal   5h reset, no fresh reading   7d ██████████ 100% (last known, read 22:16; resets Sat 18:10, in 5d 18h)   extra: out of credits
               plan renewal not known
  codex        gamma                    -          5h ░░░░░░░░░░ 9% (last known, read 23:11; resets 23:46, in 30 min)   7d ██████░░░░ 62% (last known, read 23:11; resets Wed 06:50, in 2d 7h)   unreadable: the usage endpoint could not be read - not signed in here, or it is down
               refresh failed - the windows above are the last good reading, read 23:11 (5 min ago)
               plan renewal not known
  claude       delta@example.com                   sign in again: cel gateway login anthropic
               refresh failed - there is no good reading to keep
               plan renewal not known

  POOL       ACCOUNTS               STATE
  work       uuid-alpha uuid-delta  1 of 2 usable (uuid-delta disabled) · tightest 5h 16% (uuid-alpha) · cooling none · overflow -> personal · overflowed to personal once today
  personal   uuid-beta uuid-zeta    FULL until 01:16 · 1 of 2 usable (uuid-zeta needs login) · tightest 5h 100% (uuid-beta) · cooling uuid-beta until 00:16 (others unknown) · served work's overflow 2 times today
  spare      uuid-omega             FULL - no usable account · 0 of 1 usable (uuid-omega disabled) · no window read · cooling none
  gateway.pools has 1 fault(s) - accounts it could not place are left out: cel gateway pools --check
  pools are set but not applied - the gateway still serves every account to every agent (cel gateway pools --apply)
  not in a pool: widget-lead, gizmo-orch - Claude Code on this box's own Claude login, outside the gateway

  PROVIDER     WORKSPACE    REMAINING      FLOOR    STATE
  openrouter   alpha        12.35 usd      2        ok
  openrouter   beta         1.50 usd       2        VETOED - below floor; workers will not be sent here
  deepseek     gamma        unknown usd    2        unknown - no key in this workspace
  deepseek     delta        unknown -      -        unknown - asked and could not tell
EOF
)"
  assert_eq "$out" "$want" || { _quota_teardown; return 1; }
  out="$(_text_answer "$r" 80)"
  want="$(cat <<'EOF'
  read 2 min ago
  the last read failed: the providers could not be read - the last good reading is kept - the readings below are the last good ones
  SUBSCRIPTION ACCOUNT                  POOL       WINDOWS
  claude       alpha@example.com        work       5h 16% (resets 01:31, in 2h 15m)   7d 41% (resets Wed 06:50, in 2d 7h)   7d Fable 75% (resets Wed 06:50, in 2d 7h)   
               plan renewal not known
  claude       beta@example.com         personal   5h reset, no fresh reading   7d 100% (last known, read 22:16; resets Sat 18:10, in 5d 18h)   extra: out of credits
               plan renewal not known
  codex        gamma                    -          5h 9% (last known, read 23:11; resets 23:46, in 30 min)   7d 62% (last known, read 23:11; resets Wed 06:50, in 2d 7h)   unreadable: the usage endpoint could not be read - not signed in here, or it is down
               refresh failed - the windows above are the last good reading, read 23:11 (5 min ago)
               plan renewal not known
  claude       delta@example.com                   sign in again: cel gateway login anthropic
               refresh failed - there is no good reading to keep
               plan renewal not known

  POOL       ACCOUNTS               STATE
  work       uuid-alpha uuid-delta  1 of 2 usable (uuid-delta disabled) · tightest 5h 16% (uuid-alpha) · cooling none · overflow -> personal · overflowed to personal once today
  personal   uuid-beta uuid-zeta    FULL until 01:16 · 1 of 2 usable (uuid-zeta needs login) · tightest 5h 100% (uuid-beta) · cooling uuid-beta until 00:16 (others unknown) · served work's overflow 2 times today
  spare      uuid-omega             FULL - no usable account · 0 of 1 usable (uuid-omega disabled) · no window read · cooling none
  gateway.pools has 1 fault(s) - accounts it could not place are left out: cel gateway pools --check
  pools are set but not applied - the gateway still serves every account to every agent (cel gateway pools --apply)
  not in a pool: widget-lead, gizmo-orch - Claude Code on this box's own Claude login, outside the gateway

  PROVIDER     WORKSPACE    REMAINING      FLOOR    STATE
  openrouter   alpha        12.35 usd      2        ok
  openrouter   beta         1.50 usd       2        VETOED - below floor; workers will not be sent here
  deepseek     gamma        unknown usd    2        unknown - no key in this workspace
  deepseek     delta        unknown -      -        unknown - asked and could not tell
EOF
)"
  assert_eq "$out" "$want" || { _quota_teardown; return 1; }
  _quota_teardown
}

# NO POOLS, NO POOL COLUMN: with `gateway.pools` unset the answer has no POOL
# column, no pool section and no agents line, and says nothing about a failed
# read that did not happen.
test_the_human_answer_without_pools_says_its_words_as_today() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local out want
  out="$(_text_answer "$(_text_reading no no null)" 120)"
  want="$(cat <<'EOF'
  read 2 min ago
  SUBSCRIPTION ACCOUNT                  WINDOWS
  claude       alpha@example.com        5h █░░░░░░░░░ 16% (resets 01:31, in 2h 15m)   7d ████░░░░░░ 41% (resets Wed 06:50, in 2d 7h)   7d Fable ███████░░░ 75% (resets Wed 06:50, in 2d 7h)   
               plan renewal not known
  claude       beta@example.com         5h reset, no fresh reading   7d ██████████ 100% (last known, read 22:16; resets Sat 18:10, in 5d 18h)   extra: out of credits
               plan renewal not known
  codex        gamma                    5h ░░░░░░░░░░ 9% (last known, read 23:11; resets 23:46, in 30 min)   7d ██████░░░░ 62% (last known, read 23:11; resets Wed 06:50, in 2d 7h)   unreadable: the usage endpoint could not be read - not signed in here, or it is down
               refresh failed - the windows above are the last good reading, read 23:11 (5 min ago)
               plan renewal not known
  claude       delta@example.com        sign in again: cel gateway login anthropic
               refresh failed - there is no good reading to keep
               plan renewal not known

  PROVIDER     WORKSPACE    REMAINING      FLOOR    STATE
  openrouter   alpha        12.35 usd      2        ok
  openrouter   beta         1.50 usd       2        VETOED - below floor; workers will not be sent here
  deepseek     gamma        unknown usd    2        unknown - no key in this workspace
  deepseek     delta        unknown -      -        unknown - asked and could not tell
EOF
)"
  assert_eq "$out" "$want" || { _quota_teardown; return 1; }
  _quota_teardown
}

# THE AGENTS LINE NAMES THE THREE STATES: unknown when the roster cannot be
# read, none when no Claude Code runs on this box's login, and the names when
# some do.
test_the_agents_line_says_unknown_and_none_as_today() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local out
  out="$(_text_answer "$(_text_reading yes no null)" 120)"
  assert_contains "$out" "  not in a pool: unknown - the agent list could not be read" || { _quota_teardown; return 1; }
  out="$(_text_answer "$(_text_reading yes no '[]')" 120)"
  assert_contains "$out" "  not in a pool: no agent - none runs Claude Code on this box's own login" || { _quota_teardown; return 1; }
  _quota_teardown
}

# A PROVIDER NAMED ON THE COMMAND LINE NAMES ONLY ITS OWN BALANCES.
test_the_balances_answer_names_only_the_provider_asked_for_as_today() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local out want
  out="$(_text_answer "$(_text_reading yes no '[]')" 120 openrouter)"
  want="$(cat <<'EOF'
  PROVIDER     WORKSPACE    REMAINING      FLOOR    STATE
  openrouter   alpha        12.35 usd      2        ok
  openrouter   beta         1.50 usd       2        VETOED - below floor; workers will not be sent here
EOF
)"
  assert_eq "$(sed -n '/^  PROVIDER/,$p' <<< "$out")" "$want" || { _quota_teardown; return 1; }
  _quota_teardown
}

# A READ RUNNING NOW IS SAID AT THE TOP OF THE ANSWER, AND ONLY WHILE IT RUNS.
# The refresh lock is held here, so the answer sees a read in progress.
test_a_read_running_now_is_said_at_the_top_of_the_answer() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local out fd
  mkdir -p "$CEL_CACHE"
  exec {fd}>>"$CEL_CACHE/quota-refresh.lock"
  flock -n "$fd" || { exec {fd}>&-; _quota_teardown; return 1; }
  out="$(_text_answer "$(_text_reading no no null)" 120)"
  exec {fd}>&-
  assert_contains "$out" "  read 2 min ago - a read is running now" || { _quota_teardown; return 1; }
  out="$(_text_answer "$(_text_reading no no null)" 120)"
  case "$out" in *"a read is running now"*) echo "a finished read was said to run"; _quota_teardown; return 1 ;; esac
  _quota_teardown
}

# THE ANSWER STARTS A CONSTANT NUMBER OF PROCESSES, NOT ONE PER ACCOUNT OR
# WINDOW. Counted, not timed: a PATH shim logs each jq and date the answer
# starts, then runs the real one. The answer reads its reading with one jq and
# draws it with one more, and asks the clock once. A one-account reading and a
# twelve-account one start the same number, and that number is at most three.
_count_shim() { # <dir> <log>
  local jqr dr; jqr="$(command -v jq)"; dr="$(command -v date)"
  mkdir -p "$1"
  cat > "$1/jq" <<EOF
#!/bin/bash
printf 'jq\n' >> "$2"
exec $jqr "\$@"
EOF
  cat > "$1/date" <<EOF
#!/bin/bash
printf 'date\n' >> "$2"
exec $dr "\$@"
EOF
  chmod +x "$1/jq" "$1/date"
}

# A reading with <n> accounts, three windows each, and <n> balances.
_text_many() { # <accounts>
  jq -nc --argjson now "$_TEXT_NOW" --argjson n "$1" '
    def at($s): ($now + $s) | strftime("%Y-%m-%dT%H:%M:%SZ");
    {at: ($now - 125), failed: null, pool_view: null,
     doc: {subscriptions: [range($n) as $i | {provider: (if $i % 2 == 0 then "claude" else "codex" end),
             account: "acct-\($i)", label: "acct\($i)@example.com", source: "omp", extra: {state: "enabled", reason: ""},
             windows: [{name: "5h", used_pct: ($i * 3 % 100), resets_at: at(3600 + $i), scope: null},
                       {name: "7d", used_pct: 41, resets_at: at(200000), scope: null},
                       {name: "7d", used_pct: 75, resets_at: at(200000), scope: "Fable"}]}],
           balances: [range($n) as $i | {provider: "openrouter", workspace: "ws\($i)", remaining: "4.5",
             unit: "usd", floor: "2", state: "ok", vetoed: false, account: "s\($i)"}],
           orch_pool: {live: [], disabled: []}, gateway: []}}'
}

# How many jq and date processes the cached text answer starts for one reading.
_text_procs() { # <reading>
  local dir="$T/count" log="$T/procs"
  mkdir -p "$CEL_CACHE"
  printf '%s' "$1" > "$CEL_CACHE/quota-reading.json"
  _count_shim "$dir" "$log"
  : > "$log"
  ( export PATH="$dir:$PATH" TZ=Asia/Kolkata LC_ALL=C; COLUMNS=120; cmd_quota --cached >/dev/null 2>&1 )
  wc -l < "$log" | tr -d ' '
}

test_the_human_answer_starts_a_constant_number_of_jq_and_date_processes() {
  _quota_setup
  . "$CEL_ROOT/lib/quota.sh"
  local small big
  small="$(_text_procs "$(_text_many 1)")"
  big="$(_text_procs "$(_text_many 12)")"
  _quota_teardown
  [ "$small" -le 3 ] || { echo "one account started $small jq and date processes"; return 1; }
  [ "$big" -le 3 ] || { echo "twelve accounts started $big jq and date processes"; return 1; }
}

# --- b281: the steward's pool answer and the sign-in reading, against origin/main's ------------------
#
# THE PARITY BASE is origin/main's libraries at #939 (c2447826f), extracted beside this checkout. The steward's
# pool answer (quota_pools --cached, which now reads the pools without the workspace checks) and the sign-in reading
# (quota_sign_in, now one fold for every row) must say what they said there over the same made-up vault and pools:
# a dead login, a disabled account, a sign-in that cannot be read, one account in two pools, a pool with no account,
# and pools that are not applied or not set.
_b281_old_libs() { # <dir>: origin/main's lib/
  mkdir -p "$1" && git -C "$CEL_ROOT" archive c2447826f lib | tar -x -C "$1"
}
_b281_id() { printf '%s' "$1" | sha256sum | cut -c1-6; } # the account id gateway.sh gives a uuid
_b281_cache_file() { _sub_cache_file claude uuid-widget-1 claude-aa000001-seat1@example.invalid.json; }
_b281_vault() { # <T>: two sign-ins (the second disabled), one with no JSON, and pools over them
  local t="$1" s d
  . "$CEL_ROOT/lib/quota.sh"
  export CEL_GATEWAY_STATE="$t/gw" CEL_CPA_AUTH_DIR="$t/gw/auth" CEL_CONFIG_FILE="$t/config.yaml" CEL_CACHE="$t/cache"
  export CEL_REGISTRY="$t/registry.yaml" HOME="$t/home"
  mkdir -p "$t/gw/auth" "$t/cache" "$t/home"
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  for s in 1 2; do
    d=false; [ "$s" != 2 ] || d=true
    jq -nc --arg u "uuid-widget-$s" --arg e "seat$s@example.invalid" --argjson d "$d" \
      '{type: "claude", access_token: "fixture", refresh_token: "fixture", account_uuid: $u, email: $e, disabled: $d,
        expired: "2099-01-01T00:00:00Z", account: {uuid: $u, email_address: $e}}' \
      > "$t/gw/auth/claude-aa00000$s-seat$s@example.invalid.json"
  done
  printf 'not json' > "$t/gw/auth/claude-aa000003-seat3@example.invalid.json"
  # account 1's login was refused: its last reading says so
  jq -nc '{provider: "claude", account: "uuid-widget-1", label: "seat1@example.invalid", source: "direct", windows: [],
    extra: {state: "needs_login", reason: "needs login: cel gateway login claude"}}' > "$(_b281_cache_file)"
  printf 'gateway:\n  pools:\n    work: { accounts: ["%s", "%s"] }\n    personal: { accounts: ["%s", "%s"] }\n    empty: { accounts: [] }\n  default_pool: work\n  workspace_pools:\n    alpha: work\n' \
    "$(_b281_id uuid-widget-1)" "$(_b281_id uuid-widget-3)" "$(_b281_id uuid-widget-1)" "$(_b281_id uuid-widget-2)" > "$CEL_CONFIG_FILE"
  printf '{"applied": true}\n' > "$t/gw/pools-applied.json"
}

test_b281_steward_pool_answer_and_sign_in_reading_match_origin_mains() {
  _quota_setup
  _b281_old_libs "$T/old" || { _quota_teardown; return 1; }
  _b281_vault "$T"
  . "$CEL_ROOT/lib/quota.sh"
  local new old ok=1 case_name
  for case_name in applied not_applied unset; do
    case "$case_name" in
      not_applied) rm -f "$T/gw/pools-applied.json" ;;
      unset) cp "$CEL_CONFIG_FILE" "$T/config.saved"; printf 'name: x\n' > "$CEL_CONFIG_FILE" ;;
    esac
    new="$(quota_pools --cached 2>/dev/null)"
    old="$( ( . "$T/old/lib/common.sh"; . "$T/old/lib/quota.sh"; quota_pools --cached ) 2>/dev/null )"
    [ "$new" = "$old" ] || { echo "$case_name: pools differ: new $new, origin/main $old" >&2; ok=0; }
    case "$case_name" in
      applied) assert_contains "$new" 'cooling' || ok=0 ;;
      unset) cp "$T/config.saved" "$CEL_CONFIG_FILE" ;;
      not_applied) printf '{"applied": true}\n' > "$T/gw/pools-applied.json" ;;
    esac
  done
  new="$(quota_sign_in 2>/dev/null)"
  old="$( ( . "$T/old/lib/common.sh"; . "$T/old/lib/quota.sh"; quota_sign_in ) 2>/dev/null )"
  [ "$new" = "$old" ] || { echo "sign-in reading differs: new $new, origin/main $old" >&2; ok=0; }
  assert_contains "$new" '"needs_login"' || ok=0
  _quota_teardown
  [ "$ok" = 1 ]
}

# THE POOL ANSWER DOES NOT CHECK THE WORKSPACES (b281): the steward reads the pools and whether they are applied, so the
# workspace loop (the registry, the settings, the profiles) is not run for it.
test_b281_steward_pool_answer_does_not_read_the_registry() {
  _quota_setup
  _b281_vault "$T"
  . "$CEL_ROOT/lib/quota.sh"
  registry_names() { printf x >> "$T/registry-read"; }
  quota_pools --cached >/dev/null 2>&1
  [ ! -e "$T/registry-read" ] || { echo "the pool answer read the workspace registry" >&2; _quota_teardown; return 1; }
  _quota_teardown
}

# AN UNREADABLE READING IS UNKNOWN, NEVER GONE (b281): a sign-in whose last reading cannot be read stays in the answer
# as unknown with its reason. Dropping the row would read the account as no account at all.
test_b281_an_unreadable_sign_in_reading_stays_unknown_in_the_answer() {
  _quota_setup
  _b281_vault "$T"
  . "$CEL_ROOT/lib/quota.sh"
  printf 'not json' > "$(_b281_cache_file)"
  local id state
  id="$(_b281_id uuid-widget-1)"
  state="$(quota_sign_in 2>/dev/null | jq -r --arg k "$id" '.accounts[$k].state // "missing"')"
  assert_eq "$state" unknown || { _quota_teardown; return 1; }
  _quota_teardown
}

# THE MANIFEST FACTS ARE READ ONCE, AND THE KEY'S NAME COMES WITH THEM (b281): quota_remaining takes its url, jq,
# availability and key variable from one read of the provider's entry. A cached balance for this key answers, so the
# test proves the key was found by the name its entry gives (a wrong name reads no key, and so `unknown`).
test_b281_quota_remaining_finds_the_key_by_the_name_its_manifest_entry_gives() {
  _quota_setup
  _quota_manifest_stub
  . "$CEL_ROOT/lib/quota.sh"
  local fp; fp="$(printf '%s' "$CEL_TEST_PRESENT_KEY" | sha256sum | cut -c1-12)"
  mkdir -p "$CEL_QUOTA_DIR"
  printf '42' > "$CEL_QUOTA_DIR/deadend.$fp"
  assert_eq "$(quota_remaining deadend "$T")" 42 || { _quota_teardown; return 1; }
  assert_eq "$(quota_remaining nokeyhere "$T")" unknown || { _quota_teardown; return 1; }
  _quota_teardown
}
# A filter written over two lines reaches jq whole, and the key named after it is still found. An address written as a block of its
# own is asked without the newline that ends it.
test_b281_a_balance_filter_over_two_lines_stays_whole() {
  _quota_setup
  export CEL_MANIFEST="$T/two-lines.yaml" WIDGET_TEST_KEY=fixture-widget
  printf 'providers:\n  widget:\n    key_env: WIDGET_TEST_KEY\n    balance:\n      url: |\n        https://balance.invalid/account\n      jq: |\n        .total\n        - .used\n      unit: usd\n      floor: 1\nagents: {}\n' > "$CEL_MANIFEST"
  . "$CEL_ROOT/lib/quota.sh"
  unset CEL_QUOTA_STUB
  curl() { case " $* " in *" https://balance.invalid/account "*) printf '{"total": 50, "used": 8}' ;; *) return 1 ;; esac; }
  assert_eq "$(quota_remaining widget "$T")" 42 || { unset WIDGET_TEST_KEY; _quota_teardown; return 1; }
  unset WIDGET_TEST_KEY
  _quota_teardown
}
