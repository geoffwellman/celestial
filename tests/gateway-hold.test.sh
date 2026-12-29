# shellcheck shell=bash
# THE HOLD ON THE POOLS' APPLY (b318, lib/gateway-hold.sh). The gateway is the stub of tests/lib/gateway-helpers.sh. Who is asking is
# set the way cel tells it (as in tests/update-hold.test.sh): an agent by its launch marks, core by CEL_ROLE=core, the owner by the
# terminal seam (CEL_DECIDE_TTY=1), a script or a timer by no mark and no terminal.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/gateway.sh"
source "$CEL_ROOT/lib/gateway-hold.sh"
source "$CEL_ROOT/tests/lib/gateway-helpers.sh"
source "$CEL_ROOT/lib/update-hold.sh"
source "$CEL_ROOT/lib/decide.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
# the helpers' made-up process table holds no shell of a person: here the terminal seam alone says who is one
_decide_human_chain() { return 0; }
# the plane's product and the mailbox names of these tests
_uh_plane_product() { printf widget; }
cmd_inbox() { [ "${1:-}" != whoami ] || printf '%s\n' "${CEL_INBOX_ME:-}"; }

_owner() { ( unset CEL_ROLE CEL_ROLE_FILE CEL_INBOX_ME; export CEL_DECIDE_TTY=1; "$@" ); }
_core() { ( unset CEL_ROLE_FILE CEL_INBOX_ME; export CEL_ROLE=core CEL_DECIDE_TTY=0; "$@" ); }
_agent() { local me="$1"; shift; ( unset CEL_ROLE_FILE; export CEL_ROLE=solo CEL_INBOX_ME="$me" CEL_DECIDE_TTY=0; "$@" ); }
_script() { ( unset CEL_ROLE CEL_ROLE_FILE CEL_INBOX_ME; export CEL_DECIDE_TTY=0; "$@" ); }

_gh_setup() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  _gw_door_bin_stub
  : >"$T/curl.body"
}
_gh_untouched() { # nothing was sent to the gateway and no apply is recorded
  [ ! -s "$T/curl.body" ] || { echo "a change was sent to the gateway"; return 1; }
  ! gateway_pools_applied && [ ! -e "$(gateway_pools_applying_file)" ] || { echo "an apply was recorded"; return 1; }
}

test_gateway_hold_refuses_the_apply_with_the_reason_who_placed_it_and_when_until_it_is_lifted() {
  _gh_setup
  local rc=0 out bad=""
  _core cmd_gateway pools hold --why "pi agents would be cut off" >/dev/null || bad="$bad [core could not place it]"
  out="$(_owner cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || bad="$bad [the apply went through]"
  case "$out" in *"on hold: pi agents would be cut off (placed by core, 20"*) ;; *) bad="$bad [the words: $out]" ;; esac
  _gh_untouched || bad="$bad [something was changed]"
  # the same words in the JSON that the page reads, and in doctor's line
  assert_contains "$out" "$(cmd_gateway pools --json | jq -r .hold.text)" || bad="$bad [the page has other words]"
  assert_contains "$(gateway_pools_doctor_line)" "on hold: pi agents would be cut off" || bad="$bad [doctor is silent]"
  # a dry run changes nothing, says the hold and still shows its list
  out="$(_owner cmd_gateway pools --apply --dry-run 2>&1)" || bad="$bad [the dry run is refused]"
  case "$out" in *"on hold"*) ;; *) bad="$bad [the dry run does not say the hold]" ;; esac
  _core cmd_gateway pools lift >/dev/null || bad="$bad [core could not lift it]"
  [ "$(cmd_gateway pools --json | jq -c .hold)" = null ] || bad="$bad [the JSON still has it]"
  _owner cmd_gateway pools --apply >/dev/null 2>&1 || bad="$bad [the apply is refused after the lift]"
  assert_eq "$(jq -r .event "$(gateway_state_dir)/pools-hold-history.jsonl" | paste -sd,)" "placed,lifted" || bad="$bad [the history]"
  _gw_teardown
  [ -z "$bad" ] || { echo "wrong:$bad"; return 1; }
}

test_gateway_hold_is_placed_and_lifted_by_core_the_owner_and_the_planes_lead_only() {
  _gh_setup
  local who bad=""
  for who in "_core" "_owner" "_agent widget-lead"; do
    $who cmd_gateway pools hold --why "a reason" >/dev/null 2>&1 || bad="$bad [$who may not place]"
    $who cmd_gateway pools lift >/dev/null 2>&1 || bad="$bad [$who may not lift]"
    [ ! -e "$(gateway_pools_hold_file)" ] || bad="$bad [$who left the hold]"
  done
  for who in "_script" "_agent widget-orch" "_agent bundle-lead"; do
    ! $who cmd_gateway pools hold --why "a reason" >"$T/said" 2>&1 || bad="$bad [$who placed one]"
    assert_contains "$(cat "$T/said")" "only core, the owner and the plane's lead (widget-lead) may" || bad="$bad [$who is not told why]"
    [ ! -e "$(gateway_pools_hold_file)" ] || bad="$bad [$who wrote a hold]"
  done
  _core cmd_gateway pools hold --why "a reason" >/dev/null
  for who in "_script" "_agent widget-orch" "_agent bundle-lead"; do
    ! $who cmd_gateway pools lift >/dev/null 2>&1 || bad="$bad [$who lifted it]"
    [ -e "$(gateway_pools_hold_file)" ] || bad="$bad [$who took it away]"
  done
  ! _core cmd_gateway pools hold --why "  " >/dev/null 2>&1 || bad="$bad [a hold with no reason]"
  _gw_teardown
  [ -z "$bad" ] || { echo "wrong:$bad"; return 1; }
}

# THE PLANE'S LEAD ON A BOX WHERE THE PLANE IS INSTALLED OUTSIDE EVERY WORKSPACE, and the workspace has its own clone of the repo: the
# real command, with its own way to the product (every other test here puts `widget` in its place).
test_gateway_look_and_hold_know_the_planes_lead_when_the_plane_stands_outside_the_workspace() {
  _gh_setup
  local bad="" plane="$T/plane" said
  rt_fixture_install || { _gw_teardown; return 1; } # an agent's name is the runtime's to say (cel inbox whoami)
  git clone -q --shared "$CEL_ROOT" "$plane" 2>/dev/null && git -C "$plane" remote set-url origin https://example.invalid/acme/gadget.git
  rm -rf "$plane/lib" "$plane/bin"; cp -r "$CEL_ROOT/lib" "$CEL_ROOT/bin" "$plane/"
  mkdir -p "$T/home/alpha/repos/gadget" "$T/home/beta/repos/gadget"
  printf 'name: beta\nrepos:\n  - {name: gadget, url: "https://example.invalid/other/gadget.git"}\nproducts:\n  - {name: bundle, repos: [gadget]}\n' >"$T/home/beta/workspace.yaml"
  printf 'name: alpha\nrepos:\n  - {name: gadget, url: "git@example.invalid:acme/gadget.git"}\nproducts:\n  - {name: widget, repos: [gadget]}\n' >"$T/home/alpha/workspace.yaml"
  printf 'workspaces:\n  beta: {path: "%s/home/beta"}\n  alpha: {path: "%s/home/alpha"}\n' "$T" "$T" >"$T/plane-registry.yaml"
  _as() { # <agent> <verb words...>: that agent's own shell, the real command
    local me="$1"; shift
    ( unset CEL_ROLE_FILE; export CEL_ROLE=product-lead CEL_INBOX_ME="$me" CEL_DECIDE_TTY=0 CEL_ROOT="$plane" CEL_REGISTRY="$T/plane-registry.yaml"
      cd "$T/home/alpha" && "$plane/bin/cel" gateway pools "$@" ) 2>&1
  }
  said="$(_as widget-lead look)" || bad="$bad [the lead may not look: $(cut -c1-300 <<<"$said")]"
  said="$(_as widget-lead hold --why "looked at by the lead")" || bad="$bad [the lead may not hold: $(cut -c1-300 <<<"$said")]"
  said="$(_as widget-lead lift)" || bad="$bad [the lead may not lift: $(cut -c1-300 <<<"$said")]"
  # the product of a workspace that has another repo of that name is not the plane's
  said="$(_as bundle-lead look)" && bad="$bad [another product's lead looked]"
  assert_contains "$said" "the plane's lead (widget-lead) may" || bad="$bad [the refusal does not name him: $said]"
  # two workspaces that have this very repo: cel cannot tell whose the plane is, so neither lead is
  sed -i 's|other/gadget|acme/gadget|' "$T/home/beta/workspace.yaml"
  for said in widget-lead bundle-lead; do ! _as "$said" look >/dev/null || bad="$bad [$said looked though two workspaces have the repo]"; done
  unset -f _as
  _gw_teardown
  [ -z "$bad" ] || { echo "wrong:$bad"; return 1; }
}

# THE LOOK (b326): core, the plane's lead and the owner read the list of the owner's dry run, the same words, with no sum to confirm
# with. It opens nothing: the apply with or without --dry-run, the save and the undo stay refused to an agent, whatever is in its
# environment, and it never holds the lock that the owner's apply needs.
test_gateway_look_gives_core_and_the_lead_the_owners_list_without_a_sum_and_opens_nothing() {
  _gh_setup
  local who bad="" his js rc
  his="$(_owner cmd_gateway pools --apply --dry-run --json)" || bad="$bad [the owner's dry run]"
  [ "$(jq -r .confirm <<<"$his")" != null ] || bad="$bad [the owner has no sum]"
  for who in "_core" "_agent widget-lead" "_owner"; do
    js="$($who cmd_gateway pools look --json 2>/dev/null)" || bad="$bad [$who may not look]"
    [ "$(jq -cS .affected <<<"$js")" = "$(jq -cS .affected <<<"$his")" ] || bad="$bad [$who sees another list]"
    [ "$(jq -r .confirm <<<"$js")" = null ] || bad="$bad [$who got a sum]"
    ! $who cmd_gateway pools look --apply >/dev/null 2>&1 || bad="$bad [$who: look took --apply]"
  done
  for who in "_script" "_agent widget-orch" "_agent bundle-lead"; do
    ! $who cmd_gateway pools look >"$T/said" 2>&1 || bad="$bad [$who looked]"
    assert_contains "$(cat "$T/said")" "only core, the owner and the plane's lead (widget-lead) may" || bad="$bad [$who is not told why]"
  done
  for who in "_core" "_agent widget-lead"; do
    for rc in "--apply" "--apply --dry-run" "--undo" "--undo --dry-run"; do
      ! $who cmd_gateway pools $rc >/dev/null 2>&1 || bad="$bad [$who ran $rc]"
    done
  done
  # by the real command, with the look's own mark set by hand: the file sets it back when it is read
  ! ( unset CEL_ROLE_FILE CEL_INBOX_ME; export CEL_ROLE=core _GWP_LOOK=1; "$CEL_ROOT/bin/cel" gateway pools --apply --dry-run ) >/dev/null 2>&1 \
    || bad="$bad [the mark in the environment opened the dry run]"
  js="$( ( unset CEL_ROLE_FILE CEL_INBOX_ME; export CEL_ROLE=core; "$CEL_ROOT/bin/cel" gateway pools look --json ) 2>"$T/said" )" \
    || bad="$bad [core by the real command: $(cut -c1-300 "$T/said")]"
  [ "$(jq -cS .affected.agents <<<"$js")" = "$(jq -cS .affected.agents <<<"$his")" ] || bad="$bad [the real command has another list]"
  # an apply that runs is not disturbed, and the look says so
  js="$(gateway_pools_locked() { return 0; }; _core cmd_gateway pools look 2>&1)" && bad="$bad [it looked during an apply]"
  case "$js" in *"look again when it has ended"*) ;; *) bad="$bad [the words: $js]" ;; esac
  _gh_untouched || bad="$bad [something was changed]"
  _gw_teardown
  [ -z "$bad" ] || { echo "wrong:$bad"; return 1; }
}

test_gateway_hold_only_the_owner_goes_past_it_in_his_shell_and_reads_the_reason_first() {
  _gh_setup
  local id out rc bad="" who
  _core cmd_gateway pools hold --why "pi agents would be cut off" >/dev/null
  id="$(jq -r .id "$(gateway_pools_hold_file)")"
  for who in "_core" "_agent widget-lead" "_script"; do
    ! $who cmd_gateway pools --apply --despite-hold "$id" >/dev/null 2>&1 || bad="$bad [$who went past it]"
  done
  ! _owner cmd_gateway pools --apply --despite-hold 00000000 >/dev/null 2>&1 || bad="$bad [another id went past it]"
  _gh_untouched || bad="$bad [something was changed]"
  rc=0; out="$(_owner cmd_gateway pools --apply --despite-hold "$id" 2>&1)" || rc=$?
  [ "$rc" = 0 ] || bad="$bad [the owner cannot go past it: $out]"
  case "$out" in *"pi agents would be cut off"*"prefix"*) ;; *) bad="$bad [the reason is not said before the first account]" ;; esac
  gateway_pools_applied || bad="$bad [nothing was applied]"
  [ -e "$(gateway_pools_hold_file)" ] || bad="$bad [going past it lifted it]"
  assert_eq "$(jq -r .event "$(gateway_state_dir)/pools-hold-history.jsonl" | paste -sd,)" "placed,despite" || bad="$bad [the history]"
  # with no hold, the word names nothing
  _core cmd_gateway pools lift >/dev/null
  ! _owner cmd_gateway pools --apply --despite-hold "$id" >/dev/null 2>&1 || bad="$bad [a word for no hold is taken]"
  _gw_teardown
  [ -z "$bad" ] || { echo "wrong:$bad"; return 1; }
}

# THE OWNER WHO GOES PAST A HOLD IS TOLD THE LINE THAT CARRIES IT (b320 a5): a list that needs his word is refused without --confirm, and the
# line it prints for the next try names --despite-hold with the id, or that try is refused once more.
test_gateway_hold_the_confirm_line_for_a_go_past_names_the_despite_option() {
  _gh_setup
  local id out sum
  _core cmd_gateway pools hold --why "a reason" >/dev/null
  id="$(jq -r .id "$(gateway_pools_hold_file)")"
  # a sandbox agent the apply would break: the list needs the owner's word
  mkdir -p "$XDG_DATA_HOME/cel/sandbox/receipts"
  jq -nc '{schema: 1, id: "sbx-one", owner: "alpha-lane", workspace: "alpha", provider: "daytona", purpose: "agent", state: "running",
    agent: "alpha-lane", caps: {models: ["claude-opus-5-5"]}, usage: {}, created_at: 1, updated_at: 1, last_active_at: 1,
    expires_at: 9999999999, idle_secs: 0}' >"$XDG_DATA_HOME/cel/sandbox/receipts/sbx-one.json"
  out="$(_owner cmd_gateway pools --apply --despite-hold "$id" 2>&1)" || true
  sum="$(_owner cmd_gateway pools --apply --dry-run --json | jq -r .confirm)"
  assert_contains "$out" "--apply --confirm $sum --despite-hold $id" || { echo "$out"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_hold_never_holds_the_undo_and_a_save_on_applied_pools_applies_nothing() {
  _gh_setup
  local out bad="" before
  _owner cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply failed"; _gw_teardown; return 1; }
  _core cmd_gateway pools hold --why "a reason" >/dev/null
  before="$(jq -c .pools "$(gateway_pools_applied_file)")"; : >"$T/curl.body"
  jq -nc --arg a "$SEAT1" --arg b "$SEAT2" --arg c "$SOLO" '{pools: {work: [$a], personal: [$b, $c]}, default_pool: "work"}' >"$T/move.json"
  out="$(_owner cmd_gateway pools set --file "$T/move.json" 2>&1)" || bad="$bad [the save is refused: $out]"
  case "$out" in *"saved, and the pools stay applied"*"on hold: a reason"*) ;; *) bad="$bad [the save's words: $out]" ;; esac
  [ ! -s "$T/curl.body" ] && [ "$(jq -c .pools "$(gateway_pools_applied_file)")" = "$before" ] || bad="$bad [the save was applied]"
  _owner cmd_gateway pools --undo --yes >/dev/null 2>&1 || bad="$bad [the undo is held]"
  ! gateway_pools_applied || bad="$bad [still applied after the undo]"
  _gw_teardown
  [ -z "$bad" ] || { echo "wrong:$bad"; return 1; }
}

test_gateway_hold_that_cannot_be_read_counts_as_a_hold_and_says_so() {
  _gh_setup
  local text rc out bad=""
  for text in 'not json' '' '{}' '[]' '{"id":"0a1b2c3d","placed_by":"core","placed_at":"2026-12-29T00:00:00Z","why":""}'; do
    printf '%s' "$text" >"$(gateway_pools_hold_file)"
    rc=0; out="$(_owner cmd_gateway pools --apply 2>&1)" || rc=$?
    [ "$rc" != 0 ] || bad="$bad [applied over '$text']"
    case "$out" in *"cannot be read"*"counts as a hold"*) ;; *) bad="$bad [the words for '$text': $out]" ;; esac
    [ "$(cmd_gateway pools --json | jq -r .hold.id)" = unreadable ] || bad="$bad [the page is not told of '$text']"
  done
  _gh_untouched || bad="$bad [something was changed]"
  _core cmd_gateway pools lift >/dev/null 2>&1 || bad="$bad [it cannot be lifted]"
  _owner cmd_gateway pools --apply >/dev/null 2>&1 || bad="$bad [refused after the lift]"
  _gw_teardown
  [ -z "$bad" ] || { echo "wrong:$bad"; return 1; }
}
