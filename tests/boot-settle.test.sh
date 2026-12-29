# shellcheck shell=bash
# BOX SERVICES SETTLE AFTER A BOOT. Two things a reboot left wrong until
# someone fixed them by hand. The model gateway, started before DNS worked,
# kept the catalog built into its binary and served fewer models, so agents
# on the newer ones failed. cel pages, started before tailscaled had an
# address, served on loopback only, where no other device reaches it. Now
# the steward restarts the gateway once when DNS answers, and tells the owner
# once when DNS or the tailnet never comes; cel pages and cel dash wait for
# the tailnet address as they start, and --ensure (the steward, every tick)
# moves either onto it once it is there.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/pages.sh"
source "$CEL_ROOT/lib/dash.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/ports.sh"
rt_fixture_install  # `cel steward --step` is the Rust runtime

# The owner's routine notices in the box's first workspace (alpha): the cards
# (decisions) and every record of them (updates included), and what the
# latest one says. No mailbox is no notice.
_bs_notices() { # <jq filter over the owner's routine records>
  [ -f "$T/inbox/alpha.jsonl" ] || { echo 0; return 0; }
  jq -rs "[.[] | select(.to == \"owner\" and .routine == true)] | $1" "$T/inbox/alpha.jsonl"
}
_bs_cards() { _bs_notices '[.[] | select(.kind == "decision")] | length'; }
_bs_records() { _bs_notices 'length'; }
_bs_said() { _bs_notices 'last | "\(.notice) \(.asker) \(.title): \(.happened)"'; }

# --- the model gateway's catalog ---------------------------------------------
#
# A box with the gateway installed and a fake one in its place: it is ready
# while $T/up exists and serves $T/served (one id a line) as /v1/models. Like
# CLIProxyAPI it reads its catalog only as it starts: a restart (through its
# user unit, which the fixture's systemctl says is active) serves the full
# catalog ($T/catalog) when DNS answers and the one built into the binary
# ($T/builtin) when it does not. DNS answers - getent resolves the catalog
# host - only while $T/dns exists.
_gw_setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/inbox" "$T/units" "$T/gateway" "$T/alpha"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  printf 'gateway:\n  port: 47999\n' > "$T/config.yaml"
  printf '%s\n' claude-fable-5-1 claude-opus-5-5 gpt-6.1-sol > "$T/builtin"
  printf '%s\n' claude-fable-5-1 claude-fable-5-2 claude-opus-5-5 claude-sonnet-5-5 gpt-6.1-sol > "$T/catalog"
  cat > "$T/bin/gw" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ready) [ -e "$GW/up" ] ;;
  models) jq -Rn '{data: [inputs | select(length > 0) | {id: .}]}' < "$GW/served" ;;
  *) exit 1 ;;
esac
EOF
  cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *is-active*cel-auth-gateway.service) exit 0 ;;
  *"show -p InvocationID --value cel-auth-gateway.service") cat "$GW/run" ;;
  *"restart cel-auth-gateway.service")
    printf 'restart\n' >> "$GW/restarts"; printf 'x' >> "$GW/run"
    if [ -e "$GW/dns" ]; then cp "$GW/catalog" "$GW/served"; else cp "$GW/builtin" "$GW/served"; fi ;;
esac
exit 0
EOF
  # the gateway's list of its accounts (management), when a test gives one
  printf '#!/usr/bin/env bash\ncase "$*" in */v0/management/auth-files*) cat "$GW/accounts" 2>/dev/null || exit 7 ;; *) exit 7 ;; esac\n' > "$T/bin/curl"
  printf '#!/usr/bin/env bash\n[ -e "$GW/dns" ] || exit 2\nprintf "185.199.108.133 %%s\\n" "$2"\n' > "$T/bin/getent"
  chmod +x "$T/bin/"*
  touch "$T/up" "$T/dns"
  printf 'run1' > "$T/run"
  cp "$T/catalog" "$T/served"
  export GW="$T"
}
_gw_down() { rm -rf "$T"; }
_gw_boot() { printf 'x' >> "$T/run"; } # the gateway started anew, by a reboot: its unit has another InvocationID
_gw_tick() { # [NAME=VALUE...] - one tick of the gateway_catalog step
  env PATH="$T/bin:$PATH" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" \
    CEL_CONFIG_FILE="$T/config.yaml" CEL_GATEWAY_STATE="$T/gateway" CEL_GATEWAY_STUB="$T/bin/gw" \
    CEL_SYSTEMD_DIR="$T/units" CEL_STEWARD_STATE="$T/state" CEL_STEWARD_LOCK="$T/tick.lock" "$@" \
    "$CEL_ROOT/bin/cel" steward --step gateway_catalog
}
_gw_served() { "$T/bin/gw" models | jq -r '[.data[].id] | join(" ")'; }
_gw_restarts() { grep -c . "$T/restarts" 2>/dev/null || echo 0; }

# a1. The box ran with the full catalog; it rebooted, and the gateway started
# while DNS failed, so it came up on the catalog built into the binary. While
# DNS still fails nothing is restarted (a restart could not fetch it either);
# once it answers, the gateway is restarted and serves the newer models.
test_a_gateway_started_without_dns_serves_the_full_catalog_once_dns_answers() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  rm -f "$T/dns"; _gw_boot; cp "$T/builtin" "$T/served"
  local out
  out="$(_gw_tick 2>&1)"
  assert_eq "$(_gw_served)" "claude-fable-5-1 claude-opus-5-5 gpt-6.1-sol" || { _gw_down; return 1; }
  assert_eq "$(_gw_restarts)" 0 || { echo "restarted while DNS failed: $out"; _gw_down; return 1; }
  touch "$T/dns"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_served)" "claude-fable-5-1 claude-fable-5-2 claude-opus-5-5 claude-sonnet-5-5 gpt-6.1-sol" || { _gw_down; return 1; }
  assert_eq "$(_gw_restarts)" 1 || { _gw_down; return 1; }
  assert_contains "$out" "waiting for raw.githubusercontent.com to resolve before restarting it" || { _gw_down; return 1; }
  _gw_down
}

# a2. Started anew, and /v1/models lacks ids it served before: restarted once, the
# journal and the owner told, and the next tick - the list whole again - does
# nothing more.
test_a_gateway_whose_list_shrinks_is_restarted_once_and_says_so() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  _gw_boot; printf '%s\n' claude-fable-5-1 claude-opus-5-5 gpt-6.1-sol > "$T/served"
  local out
  out="$(_gw_tick 2>&1)"
  assert_eq "$(_gw_restarts)" 1 || { echo "$out"; _gw_down; return 1; }
  assert_contains "$out" "restarted the model gateway once (systemctl --user restart cel-auth-gateway.service): /v1/models lacked 2 of the 5 models it served before (claude-fable-5-2, claude-sonnet-5-5)" || { _gw_down; return 1; }
  assert_eq "$(_bs_cards)" 1 || { _gw_down; return 1; }
  assert_contains "$(_bs_said)" "restart steward The model gateway is serving fewer models than it did: /v1/models lacked 2 of the 5 models it served before (claude-fable-5-2, claude-sonnet-5-5)." || { _gw_down; return 1; }
  assert_contains "$(_bs_said)" "the steward restarted the gateway once (systemctl --user restart cel-auth-gateway.service)" || { _gw_down; return 1; }
  out="$(_gw_tick 2>&1)"
  assert_contains "$out" "the model gateway serves every model it served before again, after one restart" || { _gw_down; return 1; }
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { _gw_down; return 1; }
  assert_eq "$(_bs_records)" 1 || { _gw_down; return 1; }
  _gw_down
}

# Applying named pools (cel gateway pools --apply) turns every bare claude id
# into one id per pool: the same models under their pools' names, not lost
# ones - no restart and no notice. A model gone from every pool is still lost.
test_catalog_watch_does_not_restart_when_bare_ids_become_pool_ids() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  printf '  pools:\n    work: { accounts: [] }\n    personal: { accounts: [] }\n' >> "$T/config.yaml"
  { sed -n 's|^claude-|work/claude-|p' "$T/catalog"; sed -n 's|^claude-|personal/claude-|p' "$T/catalog"; grep -v '^claude-' "$T/catalog"; } > "$T/served"
  local out
  out="$(_gw_tick 2>&1)"
  assert_eq "$(_gw_restarts)" 0 || { echo "restarted on pool ids: $out"; _gw_down; return 1; }
  assert_eq "$(_bs_records)" 0 || { _gw_down; return 1; }
  _gw_boot; grep -v 'claude-sonnet-5-5' "$T/served" > "$T/x" && mv "$T/x" "$T/served"
  out="$(_gw_tick 2>&1)"
  assert_eq "$(_gw_restarts)" 1 || { echo "a model gone from every pool was not seen: $out"; _gw_down; return 1; }
  assert_contains "$out" "lacked 1 of the 5 models it served before (claude-sonnet-5-5)" || { _gw_down; return 1; }
  _gw_down
}

# a2, the other way: a list that stays short after the one restart is never
# restarted again. It is looked at once more a tick later (the gateway may
# still be loading); DNS answers, so the catalog itself lists fewer models
# now: the owner is told once more, the shorter list is kept, and later
# ticks are quiet.
test_a_gateway_that_stays_short_is_restarted_once_never_in_a_loop() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  _gw_boot; cp "$T/builtin" "$T/catalog"; cp "$T/builtin" "$T/served"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { _gw_down; return 1; }
  local out
  out="$(_gw_tick 2>&1)"
  assert_contains "$out" "looking again next tick before keeping the shorter list" || { _gw_down; return 1; }
  assert_eq "$(_bs_records)" 1 || { echo "told before looking again"; _gw_down; return 1; }
  out="$(_gw_tick 2>&1)"
  assert_contains "$out" "after one restart the model gateway still lacks 2 of the 5 models it served before (claude-fable-5-2, claude-sonnet-5-5)" || { _gw_down; return 1; }
  assert_contains "$(_bs_said)" "After one restart /v1/models still lacks 2 of the 5 models it served before (claude-fable-5-2, claude-sonnet-5-5), and raw.githubusercontent.com resolves, so the catalog itself lists fewer models now." || { _gw_down; return 1; }
  local i
  for i in 1 2 3; do _gw_tick >/dev/null 2>&1; done
  assert_eq "$(_gw_restarts)" 1 || { echo "restarted again"; _gw_down; return 1; }
  # one card, the restart and its outcome
  assert_eq "$(_bs_cards)" 1 || { _gw_down; return 1; }
  assert_eq "$(_bs_records)" 2 || { _gw_down; return 1; }
  _gw_down
}

# a2, just after the restart: the gateway answers before it has loaded its
# catalog, so the first tick after the restart finds it short though the
# catalog host resolves. That is not the catalog shrinking: the full list is
# kept, nothing is said, and a tick later it serves every model again.
test_a_gateway_still_loading_after_its_restart_keeps_the_full_list() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  _gw_boot; cp "$T/builtin" "$T/served"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { _gw_down; return 1; }
  # still loading: the built-in catalog for the moment
  cp "$T/builtin" "$T/served"
  local out
  out="$(_gw_tick 2>&1)"
  assert_eq "$(_bs_records)" 1 || { echo "told while it loaded: $(_bs_said)"; _gw_down; return 1; }
  [[ "$out" != *"that is the catalog now"* ]] || { echo "kept the shorter list: $out"; _gw_down; return 1; }
  cp "$T/catalog" "$T/served"
  out="$(_gw_tick 2>&1)"
  assert_contains "$out" "the model gateway serves every model it served before again, after one restart" || { _gw_down; return 1; }
  assert_eq "$(jq -r '.ids | join(" ")' "$T/gateway/catalog.json")" "claude-fable-5-1 claude-fable-5-2 claude-opus-5-5 claude-sonnet-5-5 gpt-6.1-sol" || { _gw_down; return 1; }
  assert_eq "$(_gw_restarts)" 1 || { _gw_down; return 1; }
  assert_eq "$(_bs_records)" 1 || { _gw_down; return 1; }
  _gw_down
}

# a3. DNS never comes back within the bound: the gateway keeps serving what
# it has - never stopped, never restarted - and the owner is told once which
# models are missing. When DNS does come back it is restarted once, and the
# same card says so.
test_a_gateway_dns_never_back_keeps_serving_and_tells_the_owner_once() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  rm -f "$T/dns"; _gw_boot; cp "$T/builtin" "$T/served"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_bs_records)" 0 || { echo "told inside the bound"; _gw_down; return 1; }
  # the loss is 11 minutes old: past the bound
  jq '.since -= 660' "$T/gateway/catalog.json" > "$T/c" && mv "$T/c" "$T/gateway/catalog.json"
  local out
  out="$(_gw_tick 2>&1)"
  assert_eq "$(_bs_cards)" 1 || { _gw_down; return 1; }
  assert_contains "$out" "the model gateway lacks 2 of the 5 models it served before (claude-fable-5-2, claude-sonnet-5-5), and raw.githubusercontent.com has not resolved for 11 minutes" || { _gw_down; return 1; }
  assert_contains "$(_bs_said)" "restart steward The model gateway is serving fewer models than it did: The model gateway serves only the catalog built into cli-proxy-api: it lacks 2 of the 5 models it served before (claude-fable-5-2, claude-sonnet-5-5). It started while raw.githubusercontent.com did not resolve, and DNS has not come back in 11 minutes." || { _gw_down; return 1; }
  assert_contains "$(_bs_said)" "The gateway keeps serving what it has" || { _gw_down; return 1; }
  _gw_tick >/dev/null 2>&1; _gw_tick >/dev/null 2>&1
  assert_eq "$(_bs_records)" 1 || { echo "told twice"; _gw_down; return 1; }
  assert_eq "$(_gw_restarts)" 0 || { _gw_down; return 1; }
  [ -e "$T/up" ] && assert_eq "$(_gw_served)" "claude-fable-5-1 claude-opus-5-5 gpt-6.1-sol" || { _gw_down; return 1; }
  touch "$T/dns"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { _gw_down; return 1; }
  assert_eq "$(_gw_served)" "claude-fable-5-1 claude-fable-5-2 claude-opus-5-5 claude-sonnet-5-5 gpt-6.1-sol" || { _gw_down; return 1; }
  assert_eq "$(_bs_cards)" 1 || { _gw_down; return 1; }
  assert_contains "$(_bs_said)" "the steward restarted the gateway once" || { _gw_down; return 1; }
  _gw_down
}

_gw_core_mail() { jq -rs '[.[] | select(.to == "root") | .text // .body // .message // ""] | join("\n")' "$T/inbox/alpha.jsonl" 2>/dev/null; }

# b327 a2: the gateway served a model and took it off its list in the same run: the provider refused it, or all its accounts are at
# their limit. A restart is no cure and cuts everybody's requests: none is made, and the owner hears of each name once.
test_a_model_lost_while_the_gateway_runs_restarts_nothing_and_is_said_once() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  grep -v gpt-6.1-sol "$T/catalog" > "$T/served"
  local out i
  out="$(_gw_tick 2>&1)"
  assert_eq "$(_gw_restarts)" 0 || { echo "restarted for one refused model: $out"; _gw_down; return 1; }
  assert_contains "$out" "the model gateway lacks 1 of the 5 models it served before (gpt-6.1-sol) - not restarted" || { echo "$out"; _gw_down; return 1; }
  assert_contains "$(_bs_said)" "The gateway took them off itself: it does that when the provider refuses a model" || { _bs_said; _gw_down; return 1; }
  for i in 1 2 3; do _gw_tick >/dev/null 2>&1; done
  assert_eq "$(_gw_restarts) $(_bs_records)" "0 1" || { echo "said again, or restarted late"; _gw_down; return 1; }
  # a second name is news, once
  grep -v 'gpt-6.1-sol\|claude-opus-5-5' "$T/catalog" > "$T/served"
  _gw_tick >/dev/null 2>&1; _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts) $(_bs_records)" "0 2" || { _bs_said; _gw_down; return 1; }
  # both come back by themselves, and the full list was kept all along
  cp "$T/catalog" "$T/served"
  out="$(_gw_tick 2>&1)"
  assert_contains "$out" "serves every model it served before again" || { echo "$out"; _gw_down; return 1; }
  assert_eq "$(jq -c '[(.ids | length), .gone]' "$T/gateway/catalog.json")" '[5,null]' || { _gw_down; return 1; }
  # and a later start without the catalog is still mended (a3), and core is told why
  _gw_boot; cp "$T/builtin" "$T/served"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { echo "a start without the catalog was not mended"; _gw_down; return 1; }
  assert_contains "$(_gw_core_mail)" "it started anew and came up without 2 of the 5 models it served before" || { _gw_core_mail; _gw_down; return 1; }
  _gw_down
}

# b327 a2, in the gateway's own word (the account as CLIProxyAPI 8.0.29 lists it after one refusal, and at a limit): the notice says the
# reason and the time, and a model with such a word is no missing catalog, not even right after a start. One without it still is.
test_a_model_the_gateway_says_it_rests_is_named_with_its_reason_and_restarts_nothing() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  printf 'made-up' > "$T/gateway/management-key"; chmod 600 "$T/gateway/management-key"
  cat > "$T/accounts" <<'EOF'
{"files":[{"name":"codex-a.json","status":"error","unavailable":true,"cooldowns":[{"scope":"model","model_key":"gpt-6.1-sol","reason":"model_not_supported","retry_at":"2031-01-01T12:00:00.142197579Z","remaining_seconds":43200,"http_status":400}]},
 {"name":"claude-b.json","status":"error","unavailable":true,"cooldowns":[{"scope":"model","model_key":"claude-opus-5-5","reason":"quota","retry_at":"2031-01-01T13:00:00Z","remaining_seconds":104,"backoff_level":0,"http_status":429}]}]}
EOF
  _gw_boot; grep -v 'gpt-6.1-sol\|claude-opus-5-5' "$T/catalog" > "$T/served"
  local out; out="$(TZ=UTC _gw_tick 2>&1; _gw_tick 2>&1)"
  assert_eq "$(_gw_restarts) $(_bs_records)" "0 1" || { echo "$out"; _bs_said; _gw_down; return 1; }
  assert_contains "$(_bs_said)" "It says: claude-opus-5-5: quota, tried again at 2031-01-01 13:00; gpt-6.1-sol: model_not_supported, tried again at 2031-01-01 12:00." || { _bs_said; _gw_down; return 1; }
  [[ "$out$(_bs_said)" != *made-up* ]] || { echo "the key was printed"; _gw_down; return 1; }
  # one more name gone, without a word from the gateway, in a run that never served it: the catalog is missing after all
  _gw_boot; printf '%s\n' claude-fable-5-1 claude-sonnet-5-5 > "$T/served"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { echo "a name nobody explains was not mended"; _gw_down; return 1; }
  _gw_down
}

# A gateway that started anew and rests one model: a name it did serve since, and loses later, is a loss within that run too, and no
# restart. The one restart is one: a tick in which nothing is to be mended does not give a second.
test_a_loss_within_a_later_run_restarts_nothing_and_the_one_restart_stays_one() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  printf 'made-up' > "$T/gateway/management-key"; chmod 600 "$T/gateway/management-key"
  local rests='{"files":[{"name":"a","cooldowns":[{"scope":"model","model_key":"gpt-6.1-sol","reason":"model_not_supported","retry_at":"2031-01-01T12:00:00Z"}]}]}'
  _gw_boot; printf '%s' "$rests" > "$T/accounts"; grep -v gpt-6.1-sol "$T/catalog" > "$T/served"
  _gw_tick >/dev/null 2>&1
  grep -v 'gpt-6.1-sol\|claude-sonnet-5-5' "$T/catalog" > "$T/served"
  _gw_tick >/dev/null 2>&1; _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 0 || { echo "a loss within the later run was restarted"; _gw_down; return 1; }
  # a start without the catalog: one restart, which does not bring the name back; then the gateway rests it for a tick, then not
  rm -f "$T/accounts"; _gw_boot; grep -v gpt-6.1-sol "$T/catalog" > "$T/x"; mv "$T/x" "$T/served"; cp "$T/served" "$T/catalog"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { echo "a start without a name was not mended"; _gw_down; return 1; }
  printf '%s' "$rests" > "$T/accounts"; _gw_tick >/dev/null 2>&1
  rm -f "$T/accounts"; _gw_tick >/dev/null 2>&1; _gw_tick >/dev/null 2>&1; _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { echo "restarted a second time"; _gw_down; return 1; }
  _gw_down
}

# A record from before the run was kept (every box at the update), short at the first tick: nothing is restarted for it, and the next
# start without the catalog is mended as ever. A loss that wanted no restart does not count as hours without DNS either.
test_a_record_without_a_run_restarts_nothing_now_and_is_no_blind_spot_later() {
  _gw_setup
  mkdir -p "$T/gateway"; jq -Rn '{ids: [inputs]}' < "$T/catalog" > "$T/gateway/catalog.json"
  grep -v gpt-6.1-sol "$T/catalog" > "$T/served"
  _gw_tick >/dev/null 2>&1; _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts) $(jq -r '.since // 0' "$T/gateway/catalog.json")" "0 0" || { _gw_down; return 1; }
  _gw_boot; rm -f "$T/dns"; cp "$T/builtin" "$T/served"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_bs_records)" 1 || { echo "DNS was called missing for hours at once: $(_bs_said)"; _gw_down; return 1; }
  touch "$T/dns"; _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { echo "a later start without the catalog was not mended"; _gw_down; return 1; }
  _gw_down
}

# A tick that cannot tell the run, while a restart waits for DNS, forgets nothing: once DNS is back the restart comes.
test_a_tick_that_cannot_tell_the_run_does_not_lose_a_restart_that_waits() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  _gw_boot; rm -f "$T/dns"; cp "$T/builtin" "$T/served"
  _gw_tick >/dev/null 2>&1
  local run; run="$(cat "$T/run")"
  : > "$T/run"; _gw_tick >/dev/null 2>&1
  printf '%s' "$run" > "$T/run"; touch "$T/dns"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { echo "the restart that waited was lost"; _gw_down; return 1; }
  _gw_down
}

# b327 a1: an apply or an undo of the pools changes many names at once. While one runs, or was cut off, the steward neither restarts
# the gateway nor keeps the list of the moment - not even when the gateway started anew.
test_nothing_is_restarted_while_the_pools_are_applied_or_undone() {
  local how out fd
  for how in runs apply-cut undo-cut; do
    _gw_setup
    _gw_tick >/dev/null 2>&1
    local before; before="$(cat "$T/gateway/catalog.json")"
    _gw_boot; printf 'gpt-6.1-sol\n' > "$T/served"
    fd=""
    case "$how" in
      runs) exec {fd}>"$T/gateway/pools.lock"; flock -x "$fd" ;;
      apply-cut) printf '{"applied_at":"2026-01-01T00:00:00Z","accounts":[]}\n' > "$T/gateway/pools-applying.json" ;;
      undo-cut) printf '{"accounts":[]}\n' > "$T/gateway/pools-undo.json" ;;
    esac
    out="$(_gw_tick 2>&1; _gw_tick 2>&1)"
    [ -z "$fd" ] || exec {fd}>&-
    assert_eq "$(_gw_restarts) $(_bs_records)" "0 0" || { echo "$how: $out"; _gw_down; return 1; }
    assert_eq "$(cat "$T/gateway/catalog.json")" "$before" || { echo "$how: the list of the moment was kept"; _gw_down; return 1; }
    _gw_down
  done
}

# The other race: a tick read the names before the apply and wrote its list after the apply had forgotten it. That list stands for
# the names of before, so it is replaced and measures nothing; the same after the undo.
test_a_list_kept_from_before_an_apply_or_undo_measures_nothing_after_it() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  _gw_boot; cp "$T/builtin" "$T/served"
  printf '{"applied_at":"2026-01-01T00:00:00Z","accounts":[]}\n' > "$T/gateway/pools-applied.json"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts) $(_bs_records) $(jq '.ids | length' "$T/gateway/catalog.json")" "0 0 3" || { _gw_down; return 1; }
  rm "$T/gateway/pools-applied.json"; _gw_boot; printf 'gpt-6.1-sol\n' > "$T/served"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts) $(_bs_records) $(jq '.ids | length' "$T/gateway/catalog.json")" "0 0 1" || { _gw_down; return 1; }
  _gw_down
}

# An apply cannot begin in the middle of the steward's restart: the restart holds the pools' lock, and gives it to nothing it starts.
test_the_stewards_restart_holds_the_pools_lock() {
  _gw_setup
  _gw_tick >/dev/null 2>&1
  _gw_boot; cp "$T/builtin" "$T/served"
  sed -i 's|^case |case "$*" in *restart*) if flock -x -n "$GW/gateway/pools.lock" true; then echo free; else echo held; fi > "$GW/lock-seen"; ls -l /proc/$$/fd \| grep -c pools.lock >> "$GW/lock-seen" ;; esac\n&|' "$T/bin/systemctl"
  _gw_tick >/dev/null 2>&1
  assert_eq "$(_gw_restarts)" 1 || { _gw_down; return 1; }
  assert_eq "$(paste -sd' ' "$T/lock-seen")" "held 0" || { cat "$T/lock-seen"; _gw_down; return 1; }
  _gw_down
}

# --- the tailnet address -------------------------------------------------------
#
# A fake tailscale whose address is whatever $T/tsip holds - none while it is
# empty, when tailscaled reads as still starting - and a stand-in tailnet
# address that binds on any Linux box: 127.0.0.2 is loopback too, but not the
# 127.0.0.1 a server falls back to.
_tn_setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/inbox" "$T/alpha" "$T/units" "$T/logs" "$T/pages" "$T/pub"
  : > "$T/tsip"
  cat > "$T/bin/tailscale" <<'EOF'
#!/usr/bin/env bash
ip="$(cat "$TN/tsip" 2>/dev/null)"
case "$1 ${2:-}" in
  "ip -4") [ -n "$ip" ] || exit 1; printf '%s\n' "$ip" ;;
  "status --json") if [ -n "$ip" ]; then echo '{"BackendState":"Running"}'; else echo '{"BackendState":"Starting"}'; fi ;;
  *) exit 1 ;;
esac
EOF
  printf '#!/usr/bin/env bash\nprintf %s\n' "'{\"result\":{\"agents\":[],\"workspaces\":[],\"panes\":[]}}'" > "$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$T/bin/gh"
  chmod +x "$T/bin/"*
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  : > "$T/config.yaml"
  unset CEL_PAGES_HOST
  export TN="$T" PATH="$T/bin:$PATH" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" \
    CEL_CONFIG_FILE="$T/config.yaml" CEL_PAGES_ROOT="$T/pages" CEL_PAGES_PUBLIC_ROOT="$T/pub" \
    CEL_PAGES_LOG_DIR="$T/logs" CEL_DASH_LOG_DIR="$T/logs" CEL_DASH_PROBE_S=2
}
_tn_down() {
  local pid
  for pid in $(pgrep -f 'bin/cel (pages|dash)|tools/(pages|dash)/server\.mjs' 2>/dev/null || true); do
    tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | grep -qx "TN=$T" && kill "$pid" 2>/dev/null
  done
  [ -z "${LISTEN_PID:-}" ] || kill -- "-$LISTEN_PID" 2>/dev/null || true
  rm -rf "$T"
}
_tn_answers() { curl -sf -m 2 -o /dev/null "http://$1/"; } # <host:port>

# a4, cel pages at start: no tailnet address yet, so it waits for one and
# listens there once tailscaled has it - never on loopback in between.
test_pages_started_before_the_tailnet_address_listens_on_it_once_it_appears() {
  _tn_setup
  ( sleep 2; echo 127.0.0.2 > "$T/tsip" ) &
  CEL_PAGES_PORT=0 CEL_TAILNET_WAIT_S=60 port_listen "$T/pages.log" "$CEL_ROOT/bin/cel" pages \
    || { _tn_down; return 1; }
  assert_contains "$(cat "$T/pages.log")" "on http://127.0.0.2:$LISTEN_PORT" || { _tn_down; return 1; }
  assert_contains "$(cat "$T/pages.log")" "waiting up to 60s for the tailnet address" || { _tn_down; return 1; }
  _tn_answers "127.0.0.2:$LISTEN_PORT" || { echo "not answering on the tailnet address"; _tn_down; return 1; }
  ! _tn_answers "127.0.0.1:$LISTEN_PORT" || { echo "answering on loopback"; _tn_down; return 1; }
  _tn_down
}

# a4, cel pages under its unit: it started while there was no address and
# settled on loopback (the wait's bound was spent). Once the address is
# there, --ensure moves it onto it; the unit's `start` alone, on a unit that
# is already running, left it on loopback. The fixture's systemctl runs the
# server the way the unit does, one at a time.
test_pages_on_loopback_is_moved_to_the_tailnet_address_once_it_appears() {
  _tn_setup
  port_reserve PORT || { _tn_down; return 1; }
  cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
pid="$TN/unit.pid"
alive() { [ -f "$pid" ] && kill -0 "$(cat "$pid")" 2>/dev/null; }
case "$*" in
  *show-environment*) exit 0 ;;
  *"stop cel-pages.service") alive && kill "$(cat "$pid")"; rm -f "$pid" ;;
  *"restart cel-pages.service"|*"start cel-pages.service")
    case "$*" in *restart*) alive && { kill "$(cat "$pid")"; sleep 0.3; } ;; *) alive && exit 0 ;; esac
    setsid "$CEL_ROOT/bin/cel" pages >> "$TN/logs/unit.log" 2>&1 &
    echo $! > "$pid" ;;
esac
exit 0
EOF
  chmod +x "$T/bin/systemctl"
  export CEL_SYSTEMD_DIR="$T/units" CEL_PAGES_PORT="$PORT" CEL_TAILNET_WAIT_S=0
  _pages_ensure 0 >/dev/null 2>&1
  _tn_answers "127.0.0.1:$PORT" || { echo "did not start: $(cat "$T/logs/unit.log")"; _tn_down; return 1; }
  echo 127.0.0.2 > "$T/tsip"
  local out rc=0
  out="$(_pages_ensure 0 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _tn_down; return 1; }
  assert_contains "$out" "pages: serving on 127.0.0.1:$PORT only - moving it to the tailnet address 127.0.0.2" || { _tn_down; return 1; }
  _tn_answers "127.0.0.2:$PORT" || { echo "not on the tailnet address: $out"; _tn_down; return 1; }
  ! _tn_answers "127.0.0.1:$PORT" || { echo "still on loopback"; _tn_down; return 1; }
  # and once there, the next ensure leaves it alone
  out="$(_pages_ensure 0 2>&1)"
  assert_contains "$out" "pages already serving on $PORT" || { _tn_down; return 1; }
  _tn_down
}

# The dashboard's fixture: the box config names its port and no host.
_tn_dash() { # <port>
  printf 'dash:\n  port: %s\n' "$1" > "$T/config.yaml"
}

# a4, cel dash at start: no host pinned and no address yet, so it waits for
# one and listens there - never on loopback in between.
test_dash_started_before_the_tailnet_address_listens_on_it_once_it_appears() {
  _tn_setup
  _tn_dash 0
  ( sleep 2; echo 127.0.0.2 > "$T/tsip" ) &
  CEL_TAILNET_WAIT_S=60 port_listen "$T/dash.log" "$CEL_ROOT/bin/cel" dash --port 0 \
    || { _tn_down; return 1; }
  assert_contains "$(cat "$T/dash.log")" "on http://127.0.0.2:$LISTEN_PORT" || { _tn_down; return 1; }
  curl -sf -m 5 -o /dev/null "http://127.0.0.2:$LISTEN_PORT/api/session" || { echo "not answering on the tailnet address"; _tn_down; return 1; }
  ! curl -sf -m 2 -o /dev/null "http://127.0.0.1:$LISTEN_PORT/api/session" || { echo "answering on loopback"; _tn_down; return 1; }
  _tn_down
}

# a4, cel dash once on loopback: started (forked: no user manager) while
# there was no address, its wait spent. --ensure moves it onto the address
# once it is there - one dashboard, not a second beside the loopback one.
test_dash_on_loopback_is_moved_to_the_tailnet_address_once_it_appears() {
  _tn_setup
  port_reserve PORT || { _tn_down; return 1; }
  _tn_dash "$PORT"
  export CEL_TAILNET_WAIT_S=0
  "$CEL_ROOT/bin/cel" dash --ensure >/dev/null 2>&1
  curl -sf -m 5 -o /dev/null "http://127.0.0.1:$PORT/api/session" || { echo "did not start: $(cat "$T/logs/dash.log")"; _tn_down; return 1; }
  echo 127.0.0.2 > "$T/tsip"
  local out rc=0
  out="$("$CEL_ROOT/bin/cel" dash --ensure 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _tn_down; return 1; }
  assert_contains "$out" "dash: serving on 127.0.0.1:$PORT only - moving it to the tailnet address 127.0.0.2" || { _tn_down; return 1; }
  curl -sf -m 5 -o /dev/null "http://127.0.0.2:$PORT/api/session" || { echo "not on the tailnet address: $out"; _tn_down; return 1; }
  ! curl -sf -m 2 -o /dev/null "http://127.0.0.1:$PORT/api/session" || { echo "still on loopback"; _tn_down; return 1; }
  _tn_down
}

# A user manager for the units ensure writes into $CEL_SYSTEMD_DIR: one
# process a unit, run the way its ExecStart says.
_tn_unit_manager() {
  cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = --user ] && shift
verb="${1:-}"; unit="${2:-}"; unit="${unit%.service}"; pid="$TN/units/$unit.pid"
alive() { [ -f "$pid" ] && kill -0 "$(cat "$pid")" 2>/dev/null; }
run() {
  # shellcheck disable=SC2046
  setsid $(sed -n 's/^ExecStart=//p' "$TN/units/$unit.service") >> "$TN/logs/$unit.unit.log" 2>&1 &
  echo $! > "$pid"
}
case "$verb" in
  is-active) if alive; then echo active; exit 0; fi; echo inactive; exit 3 ;;
  start) alive || run ;;
  restart) if alive; then kill "$(cat "$pid")"; sleep 0.3; fi; run ;;
  stop) if alive; then kill "$(cat "$pid")"; fi; rm -f "$pid" ;;
esac
exit 0
EOF
  chmod +x "$T/bin/systemctl"
  export CEL_SYSTEMD_DIR="$T/units"
}

# This test's servers for one port, one a process: a server waiting for the
# address is its `cel` process (its wait runs in a subshell of it, not
# counted again), then the node server it becomes.
_tn_servers() { # <pages|dash> <port>
  local pat pids pid ppid n=0
  if [ "$1" = pages ]; then pat='bin/cel pages$|tools/pages/server\.mjs'
  else pat="bin/cel dash --port $2\$|tools/dash/server\\.mjs"; fi
  pids="$(pgrep -f "$pat" 2>/dev/null || true)"
  for pid in $pids; do
    tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | grep -qx "TN=$T" || continue
    [ "$1" != pages ] || tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | grep -qx "CEL_PAGES_PORT=$2" || continue
    read -r _ _ _ ppid _ < "/proc/$pid/stat" 2>/dev/null || continue
    grep -qx "$ppid" <<<"$pids" && continue
    n=$((n+1))
  done
  echo "$n"
}
_tn_servers_tick() { # one tick of the servers step
  env CEL_STEWARD_STATE="$T/state" CEL_STEWARD_LOCK="$T/tick.lock" "$CEL_ROOT/bin/cel" steward --step servers
}

# a4, every tick while the servers wait for the address: the steward's
# servers step ensures cel pages and cel dash each tick, for as long as
# CEL_TAILNET_WAIT_S after a boot. The server it started is waiting, not
# down: no tick says it would not start and none starts a second one beside
# it. When the address appears the one server listens there, and only there.
_tn_waiting_ensure() { # <unit|fork>
  _tn_setup
  local pp dp pub out i
  port_reserve pp && port_reserve dp && port_reserve pub || { _tn_down; return 1; }
  _tn_dash "$dp"
  export CEL_PAGES_PORT="$pp" CEL_PAGES_PUBLIC_PORT="$pub" CEL_TAILNET_WAIT_S=60
  [ "$1" = fork ] || _tn_unit_manager
  out="$(_tn_servers_tick 2>&1)"
  [[ "$out" != *"would not start"* ]] || { echo "$out"; _tn_down; return 1; }
  out="$("$CEL_ROOT/bin/cel" pages --ensure 2>&1)" || { echo "$out"; _tn_down; return 1; }
  assert_contains "$out" "pages: waiting for the tailnet address before it listens on $pp" || { _tn_down; return 1; }
  out="$("$CEL_ROOT/bin/cel" dash --ensure 2>&1)" || { echo "$out"; _tn_down; return 1; }
  assert_contains "$out" "dash: waiting for the tailnet address before it listens on $dp" || { _tn_down; return 1; }
  out="$(_tn_servers_tick 2>&1)"
  [[ "$out" != *"would not start"* ]] || { echo "$out"; _tn_down; return 1; }
  assert_eq "$(_tn_servers pages "$pp") $(_tn_servers dash "$dp")" "1 1" || { _tn_down; return 1; }
  echo 127.0.0.2 > "$T/tsip"
  for i in $(seq 1 60); do
    _tn_answers "127.0.0.2:$pp" && _tn_answers "127.0.0.2:$dp" && break
    sleep 0.25
  done
  out="$(_tn_servers_tick 2>&1)"
  [[ "$out" != *"would not start"* ]] || { echo "$out"; _tn_down; return 1; }
  assert_eq "$(_tn_servers pages "$pp") $(_tn_servers dash "$dp")" "1 1" || { _tn_down; return 1; }
  _tn_answers "127.0.0.2:$pp" && _tn_answers "127.0.0.2:$dp" \
    || { echo "not on the tailnet address: $(cat "$T/logs/"*.log)"; _tn_down; return 1; }
  ! _tn_answers "127.0.0.1:$pp" && ! _tn_answers "127.0.0.1:$dp" || { echo "on loopback too"; _tn_down; return 1; }
  _tn_down
}
test_servers_waiting_for_the_tailnet_address_under_their_units_are_not_down_or_doubled() { _tn_waiting_ensure unit; }
test_servers_waiting_for_the_tailnet_address_forked_are_not_down_or_doubled() { _tn_waiting_ensure fork; }

# Something answering on 127.0.0.1:<port>, as pages or the dashboard does on
# loopback.
_tn_loopback_server() { # <port>
  python3 -c '
import http.server,sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s): s.send_response(200); s.end_headers(); s.wfile.write(b"{}")
    def log_message(*a): pass
http.server.HTTPServer(("127.0.0.1",int(sys.argv[1])),H).serve_forever()' "$1" >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$T/servers"
  local i; for i in $(seq 1 50); do _tn_answers "127.0.0.1:$1" && return 0; sleep 0.1; done
  return 1
}
_tn_tick() { # [NAME=VALUE...] - one tick of the tailnet_binds step
  env CEL_STEWARD_STATE="$T/state" CEL_STEWARD_LOCK="$T/tick.lock" "$@" \
    "$CEL_ROOT/bin/cel" steward --step tailnet_binds
}
_tn_servers_down() { [ ! -f "$T/servers" ] || xargs kill < "$T/servers" 2>/dev/null || true; }

# a5. tailscaled is starting and the address never comes. Inside the bound
# nobody is told; past it the owner gets one notice naming each service that
# binds the tailnet address and where it is - cel pages and cel dash on
# loopback, Rex's tailnet listener, the gateway's LAN socket waiting - and is
# not told again. When the address appears the record goes.
test_no_tailnet_address_past_the_bound_tells_the_owner_once_naming_what_is_on_loopback() {
  _tn_setup
  local pp dp
  port_reserve pp || { _tn_down; return 1; }
  port_reserve dp || { _tn_down; return 1; }
  printf 'dash:\n  port: %s\nrex:\n  extra_listen:\n    - tailnet://:7878\n' "$dp" > "$T/config.yaml"
  export CEL_PAGES_PORT="$pp" CEL_SYSTEMD_DIR="$T/units"
  cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"show cel-gateway-lan.socket -p Listen --value") printf '192.168.1.9:47412 (Stream)\n100.101.102.103:47412 (Stream)\n' ;;
esac
exit 0
EOF
  chmod +x "$T/bin/systemctl"
  _tn_loopback_server "$pp" && _tn_loopback_server "$dp" || { _tn_servers_down; _tn_down; return 1; }
  _tn_tick >/dev/null 2>&1
  assert_eq "$(_bs_records)" 0 || { echo "told inside the bound"; _tn_servers_down; _tn_down; return 1; }
  # the box has had no address for 11 minutes: past the bound
  sed -i "s/^tailnet-absent [0-9]*/tailnet-absent $((EPOCHSECONDS - 660))/" "$T/state"
  local out said
  out="$(_tn_tick 2>&1)"
  assert_eq "$(_bs_cards)" 1 || { _tn_servers_down; _tn_down; return 1; }
  assert_contains "$out" "no tailnet address for 11 minutes" || { _tn_servers_down; _tn_down; return 1; }
  said="$(_bs_said)"
  assert_contains "$said" "restart steward This box has no tailnet address: tailscaled is up or starting, but this box has had no tailnet address for 11 minutes" || { _tn_servers_down; _tn_down; return 1; }
  assert_contains "$said" "cel pages - on 127.0.0.1:$pp only; cel dash - on 127.0.0.1:$dp only; Rex's tailnet listener tailnet://:7878 - a Rex server started with it exits until the address appears; the gateway's LAN socket (cel-gateway-lan.socket) - 100.101.102.103:47412 waits for the address." || { _tn_servers_down; _tn_down; return 1; }
  [[ "$said" != *192.168.1.9* ]] || { echo "named the LAN address: $said"; _tn_servers_down; _tn_down; return 1; }
  _tn_tick >/dev/null 2>&1; _tn_tick >/dev/null 2>&1
  assert_eq "$(_bs_records)" 1 || { echo "told again"; _tn_servers_down; _tn_down; return 1; }
  echo 127.0.0.2 > "$T/tsip"
  out="$(_tn_tick 2>&1)"
  assert_contains "$out" "the box has a tailnet address again" || { _tn_servers_down; _tn_down; return 1; }
  ! grep -q '^tailnet-absent' "$T/state" || { echo "the record stayed"; _tn_servers_down; _tn_down; return 1; }
  _tn_servers_down
  _tn_down
}

# a5, the other way: a box the owner took off the tailnet (logged out) is not
# waiting for an address, and is never told it has none.
test_a_box_logged_out_of_the_tailnet_is_never_told_it_has_no_address() {
  _tn_setup
  cat > "$T/bin/tailscale" <<'EOF'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  "status --json") echo '{"BackendState":"NeedsLogin"}' ;;
  *) exit 1 ;;
esac
EOF
  printf 'tailnet-absent %s 0\n' "$((EPOCHSECONDS - 3600))" > "$T/state"
  _tn_tick >/dev/null 2>&1
  assert_eq "$(_bs_records)" 0 || { _tn_down; return 1; }
  ! grep -q '^tailnet-absent' "$T/state" || { echo "the record stayed"; _tn_down; return 1; }
  _tn_down
}
