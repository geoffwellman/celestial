# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"
# The last commit whose orchestrator steps were bash.
SP_BASE=9a27ca3bb5edba464d4695367366921dc8eee17e

# THE ORCHESTRATOR STEPS (rust/crates/cel-steward/src/steps/orch.rs), run as
# `cel steward --step orchestrators|orch_pool|stale_orchestrators` against a
# fixture box. The launch, omp's usage document, the launch-line comparison
# and the build are stubbed through the bridge's suite seam
# (CEL_BRIDGE_TEST_STUBS): $SP_FX/launch-fails makes the launch fail (each
# launch is logged to the steward's state folder), $SP_FX/omp-usage.json is
# omp's answer, $SP_FX/stale.tsv the stale launches.
_ob_box() {
  sp_setup || return 1
  export W="$SP_FX/alpha"
  mkdir -p "$W/repos/widget" "$W/products/bundle"
  printf 'workspaces:\n  alpha: {path: "%s"}\n' "$W" > "$CEL_REGISTRY"
  cat > "$W/workspace.yaml" <<YAML
name: alpha
tickets: {system: linear, trigger_state: Ready}
products:
  - {name: bundle, repos: [widget], orchestrator: auto}
  - {name: lone, repos: [gadget], orchestrator: manual}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG, linear_team: ALPHA}
  - {name: gadget, url: "git@github.com:someone/gadget.git", prefix: OT, linear_team: ALPHA}
YAML
  cp "$CEL_ROOT/tests/fixtures/omp-usage.json" "$SP_FX/omp-usage.json"
  # cel_build_sha is lib/version.sh's; _CEL_VERSION keeps the bash step's own
  # `. version.sh` from putting the real one back over this
  cat > "$SP_STUBS" <<'EOF'
_steward_launch_orch() { printf '%s %s\n' "$1" "$2" >> "$SP_FX/steward/launched"; [ ! -e "$SP_FX/launch-fails" ]; }
_steward_launch_lead() { printf '%s %s\n' "$1" "$2" >> "$SP_FX/steward/leads"; [ ! -e "$SP_FX/lead-fails" ]; }
_sub_omp_usage() { cat "$SP_FX/omp-usage.json"; }
run_stale_orchestrators() { cat "$SP_FX/stale.tsv" 2>/dev/null; return 0; }
_CEL_VERSION=1
cel_build_sha() { printf 'abc1234'; }
EOF
  _ob_roster core
}
_ob_roster() { # <name...>: the agents herdr names
  local n a="" i=0
  for n in "$@"; do i=$((i + 1)); a+="${a:+,}{\"name\":\"$n\",\"agent_status\":\"idle\",\"pane_id\":\"w:p$i\",\"cwd\":\"/x\"}"; done
  printf '{"result":{"agents":[%s]}}\n' "$a" > "$SP_ROSTER"
}
_ob() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step "$1"; }
_open() { cmd_inbox open --for root --workspace alpha 2>/dev/null; }
_rows() { jq -c 'select(.from == "steward")' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null | wc -l | tr -d ' '; }
_launched() { cat "$SP_FX/steward/launched" 2>/dev/null; }
_window_passed() { sed -i '/^orch-ensure-/d; /^lead-ensure-/d' "$CEL_STEWARD_STATE" 2>/dev/null || true; }
_raise() { # <fp> <message>: an item the steward raised earlier
  cmd_inbox send root "$2" --from steward --workspace alpha --kind blocked --fp "$1" >/dev/null 2>&1
}
_card() { # <id> <title> <blocks>: an open owner card, as `cel decide ask` records one
  jq -nc --arg id "$1" --arg t "$2" --arg b "$3" \
    '{id: $id, ts: "2026-11-01T00:00:00+00:00", to: "owner", from: "root", kind: "decision", title: $t, message: $t, blocks: $b, asker: "root", options: [], context: "fixture"}' \
    >> "$CEL_INBOX_DIR/alpha.jsonl"
}
_answer() { # <id>
  printf '{"id":"1700000000000000009","ts":"2026-11-02T00:00:00+00:00","kind":"resolution","ref":"%s","by":"owner","to":"root","message":"answered"}\n' \
    "$1" >> "$CEL_INBOX_DIR/alpha.jsonl"
}

# --- ensuring orchestrators --------------------------------------------------
# Starting a declared `orchestrator: auto` product is mechanical, so the
# steward does it - at most every half hour, never a manual one, and never on
# an empty roster (herdr not answering is no evidence anyone died).
test_steward_starts_an_auto_orchestrator_once_per_window() {
  _ob_box || { sp_teardown; return 1; }
  local out; out="$(_ob orchestrators 2>/dev/null)"
  assert_contains "$out" "started bundle-orch" || { sp_teardown; return 1; }
  assert_eq "$(_launched)" "bundle alpha" || { sp_teardown; return 1; }
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_launched)" "bundle alpha" || { sp_teardown; return 1; }
  sp_teardown
}

test_steward_leaves_live_manual_and_unknown_orchestrators_alone() {
  _ob_box || { sp_teardown; return 1; }
  _ob_roster bundle-orch
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_launched)" "" || { sp_teardown; return 1; }
  # an empty roster starts nothing either
  _ob_roster
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_launched)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# --- a product's lead ---------------------------------------------------------
# The step keeps a product's lead up once the products' agents are done, where
# the product opts in (lead: true) and its agent is one the steward keeps up
# (orchestrator: auto) - and nowhere else, and not on an empty roster.
_leads() { cat "$SP_FX/steward/leads" 2>/dev/null; }
_lead_box() { # bundle (auto) and lone (manual) both opt in; bundle-orch is up
  _ob_box || return 1
  sed -i 's/orchestrator: auto}/orchestrator: auto, lead: true}/; s/orchestrator: manual}/orchestrator: manual, lead: true}/' "$W/workspace.yaml"
  _ob_roster bundle-orch
}

test_steward_orchestrators_step_keeps_an_opted_in_lead_up() {
  _ob_box || { sp_teardown; return 1; }
  _ob_roster bundle-orch
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_leads)" "" || { echo "started a lead no product asked for"; sp_teardown; return 1; }
  sed -i 's/orchestrator: auto}/orchestrator: auto, lead: true}/; s/orchestrator: manual}/orchestrator: manual, lead: true}/' "$W/workspace.yaml"
  _ob_roster
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_leads)" "" || { echo "an empty roster started a lead"; sp_teardown; return 1; }
  _ob_roster bundle-orch
  local out; out="$(_ob orchestrators 2>/dev/null)"
  # only the auto product's lead is the steward's to start
  assert_eq "$(_leads)" "bundle alpha" || { sp_teardown; return 1; }
  assert_contains "$out" "started bundle-lead - alpha/bundle has lead: true and orchestrator: auto" || { sp_teardown; return 1; }
  assert_eq "$(_launched)" "" || { sp_teardown; return 1; }
  # once per half hour, like the product's agent
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_leads)" "bundle alpha" || { sp_teardown; return 1; }
  # a live lead is left alone
  _window_passed; : > "$SP_FX/steward/leads"
  _ob_roster bundle-orch bundle-lead
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_leads)" "" || { echo "started a second lead over a live one"; sp_teardown; return 1; }
  sp_teardown
}

# The lead step is the native step's own: no bash function runs it. A bash
# _steward_leads put in the bridge shell is never asked, and the lead still
# starts.
test_steward_lead_step_runs_with_no_bridge_call() {
  _lead_box || { sp_teardown; return 1; }
  printf '%s\n' '_steward_leads() { printf "%s\n" "$*" >> "$SP_FX/steward/bridged"; }' >> "$SP_STUBS"
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(cat "$SP_FX/steward/bridged" 2>/dev/null)" "" || { echo "the step asked bash for the lead step"; sp_teardown; return 1; }
  assert_eq "$(_leads)" "bundle alpha" || { sp_teardown; return 1; }
  sp_teardown
}

# One that will not start is raised to root once per change; an owner card
# naming it holds the alert and takes it down; and once the product no longer
# asks for a lead, an open fault comes down.
test_steward_lead_alert_is_raised_once_held_by_a_card_and_comes_down() {
  _lead_box || { sp_teardown; return 1; }
  touch "$SP_FX/lead-fails"
  local out; out="$(_ob orchestrators 2>/dev/null)"
  assert_contains "$out" "could not start bundle-lead for alpha/bundle - cel agent start lead --product bundle --workspace alpha" || { sp_teardown; return 1; }
  assert_contains "$(_open)" "bundle-lead will not start" || { sp_teardown; return 1; }
  local rows; rows="$(_rows)"
  _window_passed
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_leads | wc -l | tr -d ' ')" 2 || { sp_teardown; return 1; }
  assert_eq "$(_rows)" "$rows" || { echo "the unchanged fault was said again"; sp_teardown; return 1; }
  _card 1700000000000000001 "bundle-lead credentials" "bundle-lead taking turns"
  _window_passed
  out="$(_ob orchestrators 2>/dev/null)"
  assert_contains "$out" "bundle-lead will not start for alpha/bundle and waits on owner decision 1700000000000000001" || { sp_teardown; return 1; }
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  _answer 1700000000000000001
  _window_passed
  _ob orchestrators >/dev/null 2>&1
  assert_contains "$(_open)" "bundle-lead will not start" || { sp_teardown; return 1; }
  sed -i 's/, lead: true//' "$W/workspace.yaml"
  _window_passed; : > "$SP_FX/steward/leads"
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_leads)" "" || { sp_teardown; return 1; }
  assert_eq "$(_open)" "" || { echo "the lead start fault stayed open after lead: true went"; sp_teardown; return 1; }
  sp_teardown
}

# A launch that keeps failing is retried every half hour; root hears it once.
test_steward_orchestrator_alert_is_raised_once_per_change() {
  _ob_box || { sp_teardown; return 1; }
  touch "$SP_FX/launch-fails"
  local out; out="$(_ob orchestrators 2>/dev/null)"
  assert_contains "$out" "could not start bundle-orch for alpha/bundle" || { sp_teardown; return 1; }
  assert_contains "$out" "✗" || { sp_teardown; return 1; }
  _window_passed
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_launched | wc -l | tr -d ' ')" 2 || { sp_teardown; return 1; }
  assert_eq "$(_rows)" 1 || { sp_teardown; return 1; }
  assert_contains "$(_open)" "bundle-orch will not start" || { sp_teardown; return 1; }
  # it comes back: the alert comes down
  _ob_roster bundle-orch
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# ONE LOGIN RUNS A PRODUCT. An auto product whose home is another person - or
# any home on a login that names none - is not this box's: nothing is started,
# said or raised, and a start fault raised before the home was set comes down.
test_steward_skips_a_product_whose_home_is_another_login() {
  _ob_box || { sp_teardown; return 1; }
  touch "$SP_FX/launch-fails"
  _raise orch-ensure-bundle "steward: alpha/bundle resolves orchestrator: auto and bundle-orch will not start"
  sed -i 's/orchestrator: auto}/orchestrator: auto, home: sam}/' "$W/workspace.yaml"
  printf 'people:\n  - {id: sam, login: sam-example}\n  - {id: jo, login: jo-example}\n' >> "$W/workspace.yaml"
  local me out
  for me in jo -; do
    rm -f "$W/workspace.local.yaml"
    [ "$me" = - ] || printf 'me: %s\n' "$me" > "$W/workspace.local.yaml"
    out="$(_ob orchestrators 2>&1)"
    assert_eq "$(_launched)" "" || { sp_teardown; return 1; }
    ! printf '%s' "$out" | grep -q 'started bundle\|could not start bundle' \
      || { echo "the steward spoke about a product that is not this login's ($me): $out"; sp_teardown; return 1; }
    assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  done
  # ...and on the home login it starts as before
  rm -f "$SP_FX/launch-fails"; printf 'me: sam\n' > "$W/workspace.local.yaml"
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_launched)" "bundle alpha" || { sp_teardown; return 1; }
  sp_teardown
}

# THE OWNER TURNED IT OFF ON THIS BOX: a local manual over a committed auto
# starts nothing and takes an old fault down naming the local file; a local
# auto over a committed manual starts nothing either.
test_steward_honours_a_local_manual_over_a_committed_auto() {
  _ob_box || { sp_teardown; return 1; }
  _raise orch-ensure-bundle "steward: alpha/bundle resolves orchestrator: auto and bundle-orch will not start"
  printf 'products:\n  - name: bundle\n    orchestrator: manual\n' > "$W/workspace.local.yaml"
  local out; out="$(_ob orchestrators 2>&1)"
  assert_eq "$(_launched)" "" || { sp_teardown; return 1; }
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  grep -q "manual via workspace.local.yaml" "$CEL_INBOX_DIR/alpha.jsonl" \
    || { echo "the fault did not come down naming workspace.local.yaml: $out"; sp_teardown; return 1; }
  printf 'products:\n  - name: lone\n    orchestrator: auto\n' > "$W/workspace.local.yaml"
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_launched | grep -c lone || true)" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# The steward and `cel ws up` reach the same verdict: a layout-wide auto
# starts a product that declares nothing, and a manual one is said plainly.
test_steward_follows_the_layout_and_says_manual_plainly() {
  _ob_box || { sp_teardown; return 1; }
  touch "$SP_FX/launch-fails"
  _raise orch-ensure-lone "steward: alpha/lone declares orchestrator: auto and lone-orch will not start"
  local out; out="$(_ob orchestrators 2>&1)"
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all 2>/dev/null)" \
    "alpha/lone is set to manual; nothing will start it automatically" || { sp_teardown; return 1; }
  ! printf '%s' "$out" | grep -q 'lone-orch will not start' || { sp_teardown; return 1; }
  rm -f "$SP_FX/launch-fails" "$SP_FX/steward/launched"; : > "$CEL_STEWARD_STATE"
  cat > "$W/workspace.yaml" <<YAML
name: alpha
layout: {orchestrators: auto}
products:
  - {name: bundle, repos: [widget]}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG}
YAML
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_launched)" "bundle alpha" || { sp_teardown; return 1; }
  sp_teardown
}

# THE OWNER ALREADY HAS THE QUESTION. While an open card names the agent that
# will not start, the alert stays down - one raised before the card comes down
# naming it - and when the card closes, a launch that still fails alerts again.
test_steward_orchestrator_alert_waits_while_an_owner_card_covers_it() {
  _ob_box || { sp_teardown; return 1; }
  touch "$SP_FX/launch-fails"
  _ob orchestrators >/dev/null 2>&1
  assert_contains "$(_open)" "will not start" || { sp_teardown; return 1; }
  _card 1700000000000000001 "Restore Bundle solo agent through the gateway" \
    "Main Bundle solo agent taking turns; not the separate lane"
  _window_passed
  local out; out="$(_ob orchestrators 2>/dev/null)"
  assert_contains "$out" "1700000000000000001" || { sp_teardown; return 1; }
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  local rows; rows="$(_rows)"
  _window_passed
  _ob orchestrators >/dev/null 2>&1
  assert_eq "$(_rows)" "$rows" || { sp_teardown; return 1; }
  _answer 1700000000000000001
  _window_passed
  _ob orchestrators >/dev/null 2>&1
  assert_contains "$(_open)" "bundle-orch will not start" || { sp_teardown; return 1; }
  sp_teardown
}

# A CARD HE PUT OFF STILL COVERS IT. The owner deferring the card (cel decide
# defer, until a time) chose to look later; the steward does not raise the
# alert it would raise with no card while it waits.
test_steward_orchestrator_alert_waits_while_a_deferred_owner_card_covers_it() {
  _ob_box || { sp_teardown; return 1; }
  touch "$SP_FX/launch-fails"
  _card 1700000000000000001 "Restore Bundle solo agent through the gateway" ""
  printf '{"id":"1700000000000000008","ts":"2026-11-01T01:00:00+00:00","kind":"defer","ref":"1700000000000000001","by":"owner","to":"owner","via":"cli","message":"deferred by owner: tomorrow","until_kind":"time","until":"2099-01-01T09:00:00+00:00","until_epoch":4070941200,"back":"tomorrow"}\n' \
    >> "$CEL_INBOX_DIR/alpha.jsonl"
  local out; out="$(_ob orchestrators 2>/dev/null)"
  assert_contains "$out" "1700000000000000001" || { sp_teardown; return 1; }
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  _answer 1700000000000000001
  _window_passed
  _ob orchestrators >/dev/null 2>&1
  assert_contains "$(_open)" "bundle-orch will not start" || { sp_teardown; return 1; }
  sp_teardown
}

# A card covers the agent it names as a name of its own, or the product's own
# agent; a card about another agent of the product, a longer-named agent or
# something else covers neither. Two auto products, so every card is also
# checked against the agent it must NOT hide.
test_steward_orchestrator_alert_is_covered_only_by_a_card_naming_that_agent() {
  _ob_box || { sp_teardown; return 1; }
  touch "$SP_FX/launch-fails"
  cat > "$W/workspace.yaml" <<YAML
name: alpha
products:
  - {name: bundle, repos: [widget], orchestrator: auto}
  - {name: slot, repos: [gadget], orchestrator: auto}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG}
  - {name: gadget, url: "git@github.com:someone/gadget.git", prefix: OT}
YAML
  local title blocks covers open p n=0
  while IFS='|' read -r -u 3 title blocks covers; do
    n=$((n + 1))
    rm -f "$CEL_INBOX_DIR"/alpha.*; : > "$CEL_STEWARD_STATE"
    _card 1700000000000000001 "$title" "$blocks"
    _ob orchestrators >/dev/null 2>&1
    open="$(_open)"
    for p in bundle slot; do
      if [ "$p" = "$covers" ]; then
        case "$open" in *"$p-orch will not start"*)
          echo "card '$title | $blocks' should cover $p-orch: $open"; sp_teardown; return 1 ;; esac
      else
        case "$open" in *"$p-orch will not start"*) ;; *)
          echo "card '$title | $blocks' hid $p-orch: $open"; sp_teardown; return 1 ;; esac
      fi
    done
  done 3<<'CASES'
Restore Bundle solo agent through the gateway|Main Bundle solo agent taking turns; not the working Slot Builder lane|bundle
Gateway route for the main lane|bundle-orch taking turns|bundle
Bundle orchestrator credentials|nothing else|bundle
Slot orchestrator credentials||slot
bundle-slot-builder lane stuck|bundle-slot-builder taking turns|none
bundle-slot-orch wont start||none
slot-orchestrator stuck||none
Bundle slot builder agent|the slot builder lane|none
Bundle pricing page copy|the pricing page|none
Widget agent credentials|widget-orch taking turns|none
CASES
  assert_eq "$n" 10 || { sp_teardown; return 1; }
  sp_teardown
}

# --- older launch lines ------------------------------------------------------
_stale() { # [second]: bundle-orch's difference, and lone-orch's too
  # rows as run_stale_orchestrators writes them: the restart, then its status, role and product
  printf 'bundle-orch\talpha\tmodel differs\tcel agent start orchestrator --product bundle --workspace alpha --restart\tidle\torchestrator\tbundle\n' > "$SP_FX/stale.tsv"
  [ -z "${1:-}" ] || printf 'lone-orch\talpha\tmissing inbox hook\tcel agent start orchestrator --product lone --workspace alpha --restart\tidle\torchestrator\tlone\n' >> "$SP_FX/stale.tsv"
}
_stale_message() {
  local id; id="$(cmd_inbox open --fp orch-stale --from steward --for root --workspace alpha | tail -n1)"
  jq -rs --arg id "$id" '[.[] | select(.id == $id or (.kind == "update" and .ref == $id)) | .message] | last // ""' "$CEL_INBOX_DIR/alpha.jsonl"
}
_stale_cleared() {
  jq -s '[.[] | select(.from == "steward" and .kind == "status"
          and (.message | startswith("cleared: stale launch differences in alpha")))] | length' "$CEL_INBOX_DIR/alpha.jsonl"
}
_legacy_stale_item() { # <id>
  printf '{"id":"%s","ts":"2026-10-01T00:00:00+00:00","to":"root","from":"steward","kind":"status","message":"steward: after the update to 0000000, bundle-orch runs an older launch line (model differs)","fp":"orch-stale"}\n' \
    "$1" >> "$CEL_INBOX_DIR/alpha.jsonl"
}

# Once per difference, not once per build; a card holds only the agent it
# names, and closing it makes the difference actionable again.
test_steward_launch_alert_waits_for_owner_then_reopens() {
  _ob_box || { sp_teardown; return 1; }
  _stale
  _ob stale_orchestrators >/dev/null 2>&1
  assert_contains "$(_stale_message)" "steward: after the update to abc1234, bundle-orch runs an older launch line (model differs)" || { sp_teardown; return 1; }
  local rows; rows="$(_rows)"
  _ob stale_orchestrators >/dev/null 2>&1
  assert_eq "$(_rows)" "$rows" || { sp_teardown; return 1; }
  _card 1700000000000000001 "Keep bundle-orch on its chosen model" "bundle-orch model choice"
  _ob stale_orchestrators >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --fp orch-stale --from steward --for root --workspace alpha | tail -n1)" "" || { sp_teardown; return 1; }
  rows="$(_rows)"
  _ob stale_orchestrators >/dev/null 2>&1
  # losing the report marker must not bypass an open owner card
  rm -f "$XDG_DATA_HOME/cel/update/orch-stale-reported"
  _ob stale_orchestrators >/dev/null 2>&1
  assert_eq "$(_rows)" "$rows" || { sp_teardown; return 1; }
  _answer 1700000000000000001
  _ob stale_orchestrators >/dev/null 2>&1
  assert_contains "$(_stale_message)" "bundle-orch runs an older launch line" || { sp_teardown; return 1; }
  sp_teardown
}

test_steward_launch_card_does_not_hide_another_stale_agent() {
  _ob_box || { sp_teardown; return 1; }
  _stale second
  _ob stale_orchestrators >/dev/null 2>&1
  assert_contains "$(_stale_message)" "lone-orch runs an older launch line" || { sp_teardown; return 1; }
  _card 1700000000000000001 "Keep bundle-orch on its chosen model" "bundle-orch model choice"
  _ob stale_orchestrators >/dev/null 2>&1
  local m; m="$(_stale_message)"
  assert_contains "$m" "lone-orch runs an older launch line" || { sp_teardown; return 1; }
  [[ "$m" != *bundle-orch* ]] || { echo "covered agent remained in the warning: $m"; sp_teardown; return 1; }
  local rows; rows="$(_rows)"
  _ob stale_orchestrators >/dev/null 2>&1
  assert_eq "$(_rows)" "$rows" || { sp_teardown; return 1; }
  sp_teardown
}

# F38: A REPORT MARKER THAT CANNOT BE REPLACED DOES NOT END THE TICK. The
# word went out; failing the step would skip every later step, every tick,
# while the folder stays unwritable. It is said, the step succeeds, and the
# next tick may repeat the report - as the bash step did.
test_steward_launch_marker_that_cannot_be_written_warns_and_the_step_succeeds() {
  _ob_box || { sp_teardown; return 1; }
  _stale
  # a directory in the marker's place: the new marker cannot be renamed over it
  mkdir -p "$XDG_DATA_HOME/cel/update/orch-stale-reported/x"
  local out rc=0
  out="$(_ob stale_orchestrators 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "could not record the launch-line report" || { sp_teardown; return 1; }
  assert_contains "$(_stale_message)" "bundle-orch runs an older launch line" || { sp_teardown; return 1; }
  [ ! -e "$XDG_DATA_HOME/cel/update/orch-stale-reported.tmp" ] || { echo "the temp marker was left"; sp_teardown; return 1; }
  sp_teardown
}

# CLEARED ONCE PER CHANGE: every open item under the key goes in one pass,
# under one line, however many ticks the card stays open.
test_steward_launch_cleared_is_said_once_while_the_card_stays_open() {
  _ob_box || { sp_teardown; return 1; }
  _stale
  : > "$CEL_INBOX_DIR/alpha.jsonl"
  _legacy_stale_item 1690000000000000001
  _legacy_stale_item 1690000000000000002
  _card 1700000000000000001 "Keep bundle-orch on its chosen model" "bundle-orch model choice"
  local j
  for j in 1 2 3; do _ob stale_orchestrators >/dev/null 2>&1; done
  assert_eq "$(_stale_cleared)" 1 || { sp_teardown; return 1; }
  _stale second
  _ob stale_orchestrators >/dev/null 2>&1
  assert_contains "$(_stale_message)" "lone-orch runs an older launch line" || { sp_teardown; return 1; }
  _stale
  for j in 1 2; do _ob stale_orchestrators >/dev/null 2>&1; done
  assert_eq "$(_stale_cleared)" 2 || { sp_teardown; return 1; }
  sp_teardown
}

# --- the orchestrators' own pool ---------------------------------------------
_pool() { # <jq filter over the recorded omp answer>
  jq "$1" "$CEL_ROOT/tests/fixtures/omp-usage.json" > "$SP_FX/omp-usage.json"
}
_POOL_HOT='(.reports[] | select(.provider == "anthropic") | .limits[]
            | select(.id == "anthropic:7d") | .amount.usedFraction) |= 0.9'
_POOL_DEAD='.disabledCredentials = [{id: 10, provider: "anthropic", cause: "oauth refresh failed",
            email: "ana@alpha.test", accountId: "ant-ana"}]'

test_steward_raises_one_pool_item_and_resolves_it_when_headroom_returns() {
  _ob_box || { sp_teardown; return 1; }
  _pool "$_POOL_HOT"
  local i
  for i in 1 2 3; do CEL_STEWARD_WINDOW=0 _ob orch_pool >/dev/null 2>&1; done
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -s 'length')" 1 || { sp_teardown; return 1; }
  assert_contains "$(_open)" "orchestrators' Claude pool" || { sp_teardown; return 1; }
  # garbage from omp is no evidence: the item stays
  printf 'not json' > "$SP_FX/omp-usage.json"
  _ob orch_pool >/dev/null 2>&1
  assert_contains "$(_open)" "orchestrators' Claude pool" || { sp_teardown; return 1; }
  _pool .
  _ob orch_pool >/dev/null 2>&1
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# The recorded answer has one account at 100% and two with headroom: a
# working pool, and nothing is said about it.
test_steward_is_silent_about_a_pool_with_headroom() {
  _ob_box || { sp_teardown; return 1; }
  _ob orch_pool >/dev/null 2>&1
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all 2>/dev/null)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# OWNER-ONLY, SO ONCE PER CHANGE: a disabled credential is said when it
# starts, again only when the set changes, and taken down when it is empty.
test_steward_raises_a_disabled_credential_once_per_change_of_state() {
  _ob_box || { sp_teardown; return 1; }
  local f="$CEL_INBOX_DIR/alpha.jsonl" i
  _pool "$_POOL_DEAD"
  for i in 1 2 3 4 5; do CEL_STEWARD_WINDOW=0 _ob orch_pool >/dev/null 2>&1; done
  assert_eq "$(jq -s '[.[] | select(.from == "steward" and (.message | contains("ana@alpha.test")))] | length' "$f")" 1 || { sp_teardown; return 1; }
  assert_contains "$(_open)" "omp login anthropic" || { sp_teardown; return 1; }
  _pool "$_POOL_DEAD"' | .disabledCredentials += [{provider: "anthropic", email: "ben@alpha.test", accountId: "ant-ben"}]'
  for i in 1 2 3; do CEL_STEWARD_WINDOW=0 _ob orch_pool >/dev/null 2>&1; done
  assert_eq "$(jq -s '[.[] | select(.from == "steward" and (.message | contains("ben@alpha.test")))] | length' "$f")" 1 || { sp_teardown; return 1; }
  assert_eq "$(jq -s '[.[] | select(.from == "steward" and .kind != "resolution")] | length' "$f")" 2 || { sp_teardown; return 1; }
  _pool .
  _ob orch_pool >/dev/null 2>&1
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# --- parity ------------------------------------------------------------------
# The same box through the bash step function and the native step: what each
# said, mailed and recorded (the launch log and the launch-line marker with
# it) is the same, case by case.
test_orchestrators_rust_matches_the_bash() {
  _ob_box || { sp_teardown; return 1; }
  # started: bundle has no live pane and the launch works
  sp_save; sp_case started orchestrators
  # failed: the launch fails and no card covers it - raised once
  sp_restore; touch "$SP_FX/launch-fails"
  sp_save; sp_case failed orchestrators
  # carded: a card covers it, and the alert raised earlier comes down
  sp_restore; _ob orchestrators >/dev/null 2>&1; _window_passed
  _card 1700000000000000001 "Bundle orchestrator credentials" "bundle-orch taking turns"
  sp_save; sp_case carded orchestrators
  # homed: the product runs on another login, its old fault comes down
  sp_restore; rm -f "$CEL_INBOX_DIR"/alpha.*; _ob orchestrators >/dev/null 2>&1; _window_passed
  sed -i 's/orchestrator: auto}/orchestrator: auto, home: sam}/' "$W/workspace.yaml"
  printf 'people:\n  - {id: sam, login: sam-example}\n' >> "$W/workspace.yaml"
  printf 'me: jo\n' > "$W/workspace.local.yaml"
  sp_save; sp_case homed orchestrators
  # back: it is on the roster again; empty: herdr named nobody
  sp_restore; rm -f "$W/workspace.local.yaml"; sed -i 's/, home: sam}/}/' "$W/workspace.yaml"
  _ob_roster core bundle-orch
  sp_save; sp_case back orchestrators
  sp_restore; _ob_roster
  sp_save; sp_case empty orchestrators
  local c
  for c in started failed carded homed back empty; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got started state)" "bundle alpha" || { sp_teardown; return 1; }
  assert_contains "$(sp_got failed mail)" '"fp":"orch-ensure-bundle"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got carded mail)" "waits on open owner decision <id" || { sp_teardown; return 1; }
  assert_contains "$(sp_got homed mail)" "runs on another login" || { sp_teardown; return 1; }
  assert_contains "$(sp_got back mail)" "bundle-orch is back on the roster" || { sp_teardown; return 1; }
  sp_teardown
}

test_orch_pool_rust_matches_the_bash() {
  _ob_box || { sp_teardown; return 1; }
  _pool "$_POOL_HOT"' | '"$_POOL_DEAD"
  sp_save; sp_case hot orch_pool
  sp_restore; CEL_STEWARD_WINDOW=0 _ob orch_pool >/dev/null 2>&1
  sp_save; sp_case again orch_pool
  sp_restore; printf 'not json' > "$SP_FX/omp-usage.json"
  sp_save; sp_case garbage orch_pool
  sp_restore; _pool .
  sp_save; sp_case headroom orch_pool
  local c
  for c in hot again garbage headroom; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got hot mail)" '"fp":"orch-pool"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got hot mail)" "ana@alpha.test" || { sp_teardown; return 1; }
  assert_contains "$(sp_got headroom mail)" "cleared: the orchestrators' Claude pool has headroom again" || { sp_teardown; return 1; }
  sp_teardown
}

test_stale_orchestrators_rust_matches_the_bash() {
  _ob_box || { sp_teardown; return 1; }
  _stale second
  # a marker from before keys lost the build: kept without it
  mkdir -p "$XDG_DATA_HOME/cel/update"
  printf '0000000\tlone-orch\talpha\tmissing inbox hook\n' > "$XDG_DATA_HOME/cel/update/orch-stale-reported"
  sp_save; sp_case fresh stale_orchestrators
  sp_restore; _ob stale_orchestrators >/dev/null 2>&1
  sp_save; sp_case unchanged stale_orchestrators
  sp_restore; _card 1700000000000000001 "Keep bundle-orch on its chosen model" "bundle-orch model choice"
  sp_save; sp_case covered stale_orchestrators
  sp_restore; _stale
  sp_save; sp_case all_covered stale_orchestrators
  local c
  for c in fresh unchanged covered all_covered; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got fresh mail)" "after the update to abc1234, bundle-orch runs an older launch line (model differs); lone-orch" || { sp_teardown; return 1; }
  assert_contains "$(sp_got covered out)" "bundle-orch waits on owner decision" || { sp_teardown; return 1; }
  assert_contains "$(sp_got all_covered mail)" "cleared: stale launch differences in alpha" || { sp_teardown; return 1; }
  sp_teardown
}

# THE LEAD STEP, against the bash function the orchestrators step asked
# through the bridge until it was ported (SP_BASE here is the last commit
# that did). The products' agent is up on every case, so the native step's
# own half says and records nothing: what each side said, mailed and
# recorded (the lead launch log with it) is the lead step's alone.
_lead_case() { # <name>
  sp_restore; sp_old "$T/old.r/$1" leads
  sp_restore; sp_new "$T/new.r/$1" orchestrators
}
test_lead_step_rust_matches_the_bash() {
  local SP_BASE=7ee06031bf44e430c14be701c1e896b2728e604e
  _lead_box || { sp_teardown; return 1; }
  # started: no live lead and the launch works; lone is manual
  sp_save; _lead_case started
  # window: started inside the last half hour, nothing again
  sp_restore; _ob orchestrators >/dev/null 2>&1
  sp_save; _lead_case window
  # failed: the launch fails and no card covers it - raised to root
  sp_restore; touch "$SP_FX/lead-fails"; _window_passed
  sp_save; _lead_case failed
  # unchanged: failing again past the window, the same word is not said twice
  sp_restore; _ob orchestrators >/dev/null 2>&1; _window_passed
  sp_save; _lead_case unchanged
  # carded: a card covers it, and the alert raised earlier comes down
  sp_restore; _card 1700000000000000001 "bundle-lead credentials" "bundle-lead taking turns"
  sp_save; _lead_case carded
  # back: the lead is on the roster again, the fault comes down
  sp_restore; sed -i '/1700000000000000001/d' "$CEL_INBOX_DIR/alpha.jsonl"; _ob_roster bundle-orch bundle-lead
  sp_save; _lead_case back
  # unwanted: the product no longer asks for a lead, the fault comes down
  sp_restore; _ob_roster bundle-orch; sed -i 's/, lead: true//' "$W/workspace.yaml"
  sp_save; _lead_case unwanted
  # homed: the product runs on another login, the fault comes down
  sp_restore; sed -i 's/orchestrator: auto}/orchestrator: auto, lead: true, home: sam}/' "$W/workspace.yaml"
  printf 'people:\n  - {id: sam, login: sam-example}\n' >> "$W/workspace.yaml"
  printf 'me: jo\n' > "$W/workspace.local.yaml"
  sp_save; _lead_case homed
  # empty: herdr named nobody
  sp_restore; _ob_roster
  sp_save; _lead_case empty
  local c
  for c in started window failed unchanged carded back unwanted homed empty; do
    sp_same "$c" || { sp_teardown; return 1; }
    printf 'lead parity %s: rc %s, %s out, %s mail, %s state lines - same\n' "$c" "$(sp_got "$c" rc)" \
      "$(sp_got "$c" out | wc -l)" "$(sp_got "$c" mail | wc -l)" "$(sp_got "$c" state | wc -l)" >&2
  done
  assert_contains "$(sp_got started out)" "started bundle-lead" || { sp_teardown; return 1; }
  assert_contains "$(sp_got started state)" "bundle alpha" || { sp_teardown; return 1; }
  assert_eq "$(sp_got window out)" "" || { sp_teardown; return 1; }
  assert_contains "$(sp_got failed mail)" '"fp":"lead-ensure-bundle"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got carded mail)" "waits on open owner decision <id" || { sp_teardown; return 1; }
  assert_contains "$(sp_got back mail)" "bundle-lead is back on the roster" || { sp_teardown; return 1; }
  assert_contains "$(sp_got unwanted mail)" "lead is not this box's to keep up" || { sp_teardown; return 1; }
  assert_contains "$(sp_got homed mail)" "lead is not this box's to keep up" || { sp_teardown; return 1; }
  sp_teardown
}

# --- a sandboxed orchestrator is the product's (b153) -------------------------
# The roster lists host agents only: a product whose orchestrator runs in a
# sandbox is present while that sandbox is running, or stopped and resumable by
# mail (cel idle-stopped it); a host one is started beside it only once the
# sandbox is gone for good - destroyed, stopped by the owner, past its end of
# life, or at its maximum lifetime - and says why.
# A complete receipt for the agent in workspace alpha (cel sandbox list reads it).
_ob_sandbox() { # <id> <state> [stopped_by] [expires-in seconds] [retired_at]
  local d="$XDG_DATA_HOME/cel/sandbox/receipts" now
  now="$(date +%s)"
  mkdir -p "$d"
  jq -nc --arg id "$1" --arg s "$2" --arg by "${3:-}" --argjson exp "$((now + ${4:-3600}))" \
    --argjson now "$now" --argjson ret "${5:-0}" \
    '{schema: 1, id: $id, owner: "bundle", workspace: "alpha", provider: "daytona", purpose: "agent",
      agent: "bundle-orch", state: $s, created_at: $now, updated_at: $now, last_active_at: $now,
      expires_at: $exp, life: {stopped_by: $by, retired_at: $ret}}' > "$d/$1.json"
}
test_steward_does_not_start_a_host_orchestrator_beside_a_running_or_mail_resumable_sandboxed_one() {
  local st
  for st in running stopped; do
    _ob_box || { sp_teardown; return 1; }
    _ob_sandbox sb-live "$st"
    _ob orchestrators >/dev/null 2>&1
    if [ -n "$(_launched)" ]; then echo "$st sandbox: a host orchestrator was started beside it: $(_launched)"; sp_teardown; return 1; fi
    sp_teardown
  done
}
test_steward_starts_the_host_orchestrator_and_says_why_once_its_sandbox_is_gone_for_good() {
  local c out st by exp ret why
  # state | stopped_by | expires-in | retired_at | the reason the step must say
  for c in "stopped||-60|0|past its end of life" \
           "stopped||3600|1700000000|maximum lifetime" \
           "destroyed|||0|sandbox sb-gone is destroyed" \
           "stopped|owner|3600|0|stopped by the owner"; do
    IFS='|' read -r st by exp ret why <<<"$c"
    _ob_box || { sp_teardown; return 1; }
    _ob_sandbox sb-gone "$st" "$by" "${exp:-3600}" "${ret:-0}"
    out="$(_ob orchestrators 2>/dev/null)"
    assert_eq "$(_launched)" "bundle alpha" || { echo "$c: no host start"; sp_teardown; return 1; }
    assert_contains "$out" "started bundle-orch" || { sp_teardown; return 1; }
    [ -z "$why" ] || assert_contains "$out" "$why" || { echo "$c: the reason was not said: $out"; sp_teardown; return 1; }
    sp_teardown
  done
}
