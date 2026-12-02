# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)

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
  have flock || return 0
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

# The same for every other shared writer: first-seen records, forgets and the
# service down-counts, interleaved.
test_steward_concurrent_first_seen_forget_and_service_writes_lose_none() {
  have flock || return 0
  local T i bad=0; T="$(mktemp -d)"
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  for i in $(seq 1 24); do printf 'old-%s 100\n' "$i"; done > "$T/state"
  _mixed_write() {
    case $(( $1 % 3 )) in
      0) _steward_first_seen "seen-$1" >/dev/null ;;
      1) _steward_forget "old-$1" ;;
      2) _steward_svc_write "alpha/svc$1" 2 1 ;;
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

test_steward_agent_name_matches_cel_run() {
  assert_eq "$(_steward_agent_name 'widget-games/orch')" "widget-games-orch"
}

# A worker's mailbox name and its herdr agent name are the same string by
# construction - that identity is what lets the steward nudge a worker at all,
# so it is asserted rather than assumed. Both go through the same sanitiser
# from <repo>-<branch>; only the separator in the source differs.
test_worker_mailbox_name_is_its_agent_name() {
  source "$CEL_ROOT/lib/inbox.sh"
  source "$CEL_ROOT/lib/run.sh"
  assert_eq "$(_inbox_sanitise 'widget-WG-1-feature')" "$(_run_agent_name 'widget/WG-1-feature')"
  # and a hyphenated repo name survives both intact
  assert_eq "$(_inbox_sanitise 'long-product-name-ABCD-38-x')" "$(_run_agent_name 'long-product-name/ABCD-38-x')"
}
# Any mailbox that is neither root nor <repo>-orch is a worker, and resolves
# to the agent of the same name.
test_worker_mailbox_resolves_to_a_want_name() {
  assert_eq "$(_steward_mailbox_want root alpha)" "alpha-root"
  assert_eq "$(_steward_mailbox_want widget-orch alpha)" "widget-orch"
  assert_eq "$(_steward_mailbox_want widget-wg-1-feature alpha)" "widget-wg-1-feature"
}

# Exercise the real workspace env loader and the whole sweep. The curl
# double records where each key was used, including the GraphQL team.
_ready_workspaces() {
  T="$(mktemp -d)"
  mkdir -p "$T/alpha" "$T/beta"
  export CEL_REGISTRY="$T/registry.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\ntickets: {system: linear}\nrepos: [{name: widget, linear_team: ALPHA}]\n' > "$T/alpha/workspace.yaml"
  printf 'name: beta\ntickets: {system: linear}\nrepos: [{name: widget, linear_team: BETA}]\n' > "$T/beta/workspace.yaml"
  printf 'LINEAR_API_KEY=fixture-alpha\nCEL_ISOLATION_MARKER=alpha\n' > "$T/alpha/env.local"
  export CEL_ISOLATION_MARKER=parent
  : > "$T/requests"
  curl() {
    local argv="$*" url="" body="" headers=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -H)
          case "$2" in
            @-) headers="$(cat)" ;;
            Authorization:*) headers="$2" ;;
          esac
          shift 2 ;;
        -d) body="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
      esac
    done
    jq -nc --arg url "$url" --arg argv "$argv" --arg headers "$headers" \
      --argjson body "$body" '{url:$url, argv:$argv, headers:$headers, body:$body}' >> "$T/requests"
    printf '{"data":{"issues":{"nodes":[]}}}'
  }
}

test_ready_workspaces_do_not_share_credentials_or_modify_parent() {
  _ready_workspaces
  unset LINEAR_API_KEY
  _steward_ready_tickets
  assert_eq "${LINEAR_API_KEY+set}" ""
  assert_eq "$CEL_ISOLATION_MARKER" parent
  assert_eq "$(jq -sc '[.[] | [.url, .body.variables.k, .headers]]' "$T/requests")" \
    '[["https://api.linear.app/graphql","ALPHA","Authorization: fixture-alpha"]]'
  assert_eq "$(jq -s '[.[] | .argv | contains("fixture-alpha")] | any' "$T/requests")" false
  assert_eq "$(jq -r '.body.variables.st' "$T/requests")" Ready

  # Giving B its own key must enable B, without changing A's identity.
  printf 'LINEAR_API_KEY=fixture-beta\n' > "$T/beta/env.local"
  : > "$T/requests"
  _steward_ready_tickets
  assert_eq "$(jq -sc '[.[] | [.body.variables.k, .headers]]' "$T/requests")" \
    '[["ALPHA","Authorization: fixture-alpha"],["BETA","Authorization: fixture-beta"]]'
  assert_eq "$(jq -s '[.[] | .argv | test("fixture-alpha|fixture-beta")] | any' "$T/requests")" false
  assert_eq "${LINEAR_API_KEY+set}" ""
  assert_eq "$CEL_ISOLATION_MARKER" parent
  rm -rf "$T"
}

test_ready_workspaces_preserve_explicit_caller_credential_fallback() {
  _ready_workspaces
  export LINEAR_API_KEY=fixture-parent
  _steward_ready_tickets
  assert_eq "$(jq -sc '[.[] | [.body.variables.k, .headers]]' "$T/requests")" \
    '[["ALPHA","Authorization: fixture-alpha"],["BETA","Authorization: fixture-parent"]]'
  assert_eq "$LINEAR_API_KEY" fixture-parent
  assert_eq "$CEL_ISOLATION_MARKER" parent
  rm -rf "$T"
}

# Where does a <p>-orch live? A DECLARED product has its own directory; an
# implicit one is just a repo. The steward cannot read workspace.yaml to tell
# them apart (identity is derived from paths, deliberately), so the
# directory's existence is the test. Both cwd-fallback sweeps share this one
# function so they cannot drift.
test_steward_orch_dir_prefers_a_declared_product() {
  local T; T="$(mktemp -d)"
  mkdir -p "$T/products/bundle" "$T/repos/lone"
  assert_eq "$(_steward_orch_dir "$T" bundle-orch)" "$T/products/bundle"
  assert_eq "$(_steward_orch_dir "$T" lone-orch)" "$T/repos/lone"
  rm -rf "$T"
}

# --- ensuring orchestrators ------------------------------------------------
# Starting a declared `orchestrator: auto` product is mechanical, so the
# steward does it the same way it ensures a dashboard.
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
  # `cel run` for real would start a pane on the live box.
  _steward_launch_orch() { printf '%s %s\n' "$1" "$2" >> "$T/launched"; return "${STUB_LAUNCH_RC:-0}"; }
  ROSTER='{"result":{"agents":[{"name":"alpha-root","agent_status":"idle","pane_id":"w:p1"}]}}'
  LIVE_ROSTER='{"result":{"agents":[{"name":"bundle-orch","agent_status":"idle","pane_id":"w:p2"}]}}'
}

test_steward_starts_an_auto_orchestrator_once_per_window() {
  _orch_fixture
  local out; out="$(_steward_orchestrators "$ROSTER")"
  assert_contains "$out" "bundle"
  assert_eq "$(cat "$T/launched")" "bundle alpha"
  # a second tick inside the 30 minute window must not launch again
  _steward_orchestrators "$ROSTER" >/dev/null
  assert_eq "$(wc -l < "$T/launched")" "1"
  rm -rf "$T"
}

test_steward_leaves_live_manual_and_unknown_orchestrators_alone() {
  _orch_fixture
  _steward_orchestrators "$LIVE_ROSTER" >/dev/null   # bundle-orch already up
  assert_eq "$(cat "$T/launched")" ""
  # `lone` is manual and is never started, live or not
  assert_eq "$(grep -c lone "$T/launched" || true)" "0"
  rm -rf "$T"
}

# Herdr unreachable reads as an empty roster, and an empty roster is not
# evidence that anyone died.
test_steward_starts_nothing_when_the_roster_is_empty() {
  _orch_fixture
  _steward_orchestrators '{"result":{"agents":[]}}' >/dev/null
  assert_eq "$(cat "$T/launched")" ""
  rm -rf "$T"
}

test_steward_reports_a_failed_orchestrator_launch() {
  _orch_fixture
  local out; out="$(STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER")"
  assert_contains "$out" "bundle"
  assert_contains "$out" "✗"
  rm -rf "$T"
}

# ONE LOGIN RUNS A PRODUCT. An auto product whose products[].home is another
# person - or any home, on a login that names no person - is not this box's
# to start: the steward starts nothing, says nothing and raises nothing.
test_steward_skips_a_product_whose_home_is_another_login_silently() {
  _orch_fixture
  RAISED="$T/raised"; : > "$RAISED"
  _steward_raise() { printf '%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" >> "$RAISED"; }
  sed -i 's/orchestrator: auto}/orchestrator: auto, home: sam}/' "$T/alpha/workspace.yaml"
  printf 'people:\n  - {id: sam, login: sam-example}\n  - {id: jo, login: jo-example}\n' >> "$T/alpha/workspace.yaml"
  local me out
  for me in jo -; do
    rm -f "$T/alpha/workspace.local.yaml"
    [ "$me" = - ] || printf 'me: %s\n' "$me" > "$T/alpha/workspace.local.yaml"
    : > "$T/state"
    out="$(STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" 2>&1)"
    assert_eq "$(cat "$T/launched")" "" || { rm -rf "$T"; return 1; }
    ! printf '%s' "$out" | grep -q bundle \
      || { echo "the steward spoke about a product that is not this login's ($me): $out"; rm -rf "$T"; return 1; }
    assert_eq "$(cat "$RAISED")" "" || { rm -rf "$T"; return 1; }
    assert_eq "$(_steward_rows)" "0" || { rm -rf "$T"; return 1; }
  done
  # ...and on the home login it starts as before
  printf 'me: sam\n' > "$T/alpha/workspace.local.yaml"
  _steward_orchestrators "$ROSTER" >/dev/null
  assert_eq "$(cat "$T/launched")" "bundle alpha"
  rm -rf "$T"
}
# A fault raised before the home was set comes down once it is set.
test_steward_clears_an_old_start_fault_for_a_product_now_homed_elsewhere() {
  _orch_fixture
  _steward_raise alpha "orch-ensure-bundle" blocked "steward: alpha/bundle resolves orchestrator: auto and bundle-orch will not start"
  sed -i 's/orchestrator: auto}/orchestrator: auto, home: sam}/' "$T/alpha/workspace.yaml"
  printf 'people:\n  - {id: sam, login: sam-example}\n' >> "$T/alpha/workspace.yaml"
  printf 'me: jo\n' > "$T/alpha/workspace.local.yaml"
  _steward_orchestrators "$ROSTER" >/dev/null 2>&1
  ! cmd_inbox open --for root --workspace alpha 2>/dev/null | grep -q 'bundle-orch will not start' \
    || { echo "the stale start fault is still open"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/launched")" ""
  rm -rf "$T"
}
# THE OWNER TURNED IT OFF ON THIS BOX. A workspace.local.yaml
# `orchestrator: manual` over a committed auto: the steward starts nothing,
# raises nothing, and an old start fault comes down naming the local file.
test_steward_honours_a_local_manual_over_a_committed_auto() {
  _orch_fixture
  export CEL_YAML_CACHE="$T/cache"
  _steward_raise alpha "orch-ensure-bundle" blocked "steward: alpha/bundle resolves orchestrator: auto and bundle-orch will not start"
  printf 'products:\n  - name: bundle\n    orchestrator: manual\n' > "$T/alpha/workspace.local.yaml"
  local out; out="$(_steward_orchestrators "$ROSTER" 2>&1)"
  assert_eq "$(cat "$T/launched")" "" || { rm -rf "$T"; return 1; }
  ! cmd_inbox open --for root --workspace alpha 2>/dev/null | grep -q 'bundle-orch will not start' \
    || { echo "the start fault is still open"; rm -rf "$T"; return 1; }
  grep -rq "manual via workspace.local.yaml" "$CEL_INBOX_DIR" \
    || { echo "the fault did not come down naming workspace.local.yaml: $out"; rm -rf "$T"; return 1; }
  # ...and a local auto over the committed manual `lone` starts nothing
  printf 'products:\n  - name: lone\n    orchestrator: auto\n' > "$T/alpha/workspace.local.yaml"
  : > "$T/state"; : > "$T/launched"
  _steward_orchestrators "$ROSTER" >/dev/null 2>&1
  assert_eq "$(grep -c lone "$T/launched" || true)" "0"
  unset CEL_YAML_CACHE
  rm -rf "$T"
}
# With no people:, home: or me: the steward starts the auto product as
# before; a me: alone changes nothing.
test_steward_without_home_keys_is_unchanged() {
  _orch_fixture
  printf 'me: jo\n' > "$T/alpha/workspace.local.yaml"
  _steward_orchestrators "$ROSTER" >/dev/null
  assert_eq "$(cat "$T/launched")" "bundle alpha"
  rm -rf "$T"
}

# An open owner card, written the way `cel decide ask` records one.
_owner_card() { # <ws> <id> <title> <blocks>
  jq -nc --arg id "$2" --arg t "$3" --arg b "$4" \
    '{id: $id, ts: "2026-11-01T00:00:00+00:00", to: "owner", from: "root", kind: "decision", title: $t, message: $t, blocks: $b, asker: "root", options: [], context: "fixture"}' \
    >> "$CEL_INBOX_DIR/$1.jsonl"
}
_steward_rows() { jq -c 'select(.from == "steward")' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null | wc -l | tr -d ' '; }

# A launch that keeps failing is retried every half hour; root hears about it
# once, not on every retry.
test_steward_orchestrator_alert_is_raised_once_per_change() {
  _orch_fixture
  STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" >/dev/null 2>&1
  : > "$T/state"   # the half-hour retry window has passed
  STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" >/dev/null 2>&1
  assert_eq "$(wc -l < "$T/launched" | tr -d ' ')" "2"
  assert_eq "$(_steward_rows)" "1"
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "bundle-orch will not start"
  rm -rf "$T"
}

# THE OWNER ALREADY HAS THE QUESTION. While an open `cel decide` card names the
# agent that will not start, the alert stays down - and one raised before the
# card was filed comes down saying which card holds it. When the card closes,
# a launch that still fails is an alert again.
test_steward_orchestrator_alert_waits_while_an_owner_card_covers_it() {
  _orch_fixture
  STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "will not start"
  _owner_card alpha 1700000000000000001 "Restore Bundle solo agent through the gateway" \
    "Main Bundle solo agent taking turns; not the separate lane"
  : > "$T/state"
  local out; out="$(STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" 2>&1)"
  assert_contains "$out" "1700000000000000001"
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  local rows; rows="$(_steward_rows)"
  : > "$T/state"
  STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" >/dev/null 2>&1
  assert_eq "$(_steward_rows)" "$rows"
  printf '{"id":"1700000000000000009","ts":"2026-11-02T00:00:00+00:00","kind":"resolution","ref":"1700000000000000001","by":"owner","to":"root","message":"answered"}\n' \
    >> "$CEL_INBOX_DIR/alpha.jsonl"
  : > "$T/state"
  STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "bundle-orch will not start"
  rm -rf "$T"
}

# A card covers the agent it names as a name of its own, or the product's own
# agent ("<Product> orchestrator", "<Product> solo agent"); a card about
# another agent of the same product, a longer-named agent or something else
# of the product's covers neither. Two auto products, so every card is also
# checked against the agent it must NOT hide.
test_steward_orchestrator_alert_is_covered_only_by_a_card_naming_that_agent() {
  local title blocks covers open p n=0
  # The cases arrive on their own descriptor, so nothing the sweep runs can
  # read them off stdin and leave a case untested.
  while IFS='|' read -r -u 3 title blocks covers; do
    n=$((n + 1))
    _orch_fixture
    cat > "$T/alpha/workspace.yaml" <<YAML
name: alpha
tickets: {system: linear, trigger_state: Ready}
products:
  - {name: bundle, repos: [widget], orchestrator: auto}
  - {name: slot, repos: [gadget], orchestrator: auto}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG, linear_team: ALPHA}
  - {name: gadget, url: "git@github.com:someone/gadget.git", prefix: OT, linear_team: ALPHA}
YAML
    _owner_card alpha 1700000000000000001 "$title" "$blocks"
    STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" >/dev/null 2>&1
    open="$(cmd_inbox open --for root --workspace alpha)"
    for p in bundle slot; do
      if [ "$p" = "$covers" ]; then
        case "$open" in *"$p-orch will not start"*)
          echo "card '$title | $blocks' should cover $p-orch: $open"; rm -rf "$T"; return 1 ;; esac
      else
        case "$open" in *"$p-orch will not start"*) ;; *)
          echo "card '$title | $blocks' hid $p-orch: $open"; rm -rf "$T"; return 1 ;; esac
      fi
    done
    rm -rf "$T"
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
  assert_eq "$n" "10"
}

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
    printf 'bundle-orch\talpha\tmodel differs\tcel run orchestrator --product bundle --workspace alpha --restart\n'
    [ -z "${SECOND_STALE_AGENT:-}" ] || printf 'lone-orch\talpha\tmissing inbox hook\tcel run orchestrator --product lone --workspace alpha --restart\n'
    return 0
  }
}
_stale_launch_message() {
  local id; id="$(_inbox_open_fp alpha orch-stale steward root)"
  jq -rs --arg id "$id" '[.[] | select(.id == $id or (.kind == "update" and .ref == $id)) | .message] | last // ""' "$CEL_INBOX_DIR/alpha.jsonl"
}

test_steward_launch_alert_waits_for_owner_then_reopens_in_same_build() {
  _stale_launch_fixture
  _steward_stale_orchestrators >/dev/null
  assert_contains "$(_stale_launch_message)" "bundle-orch runs an older launch line"
  _owner_card alpha 1700000000000000001 "Keep bundle-orch on its chosen model" "bundle-orch model choice"
  _steward_stale_orchestrators >/dev/null
  assert_eq "$(_inbox_open_fp alpha orch-stale steward root)" ""
  local rows; rows="$(_steward_rows)"
  _steward_stale_orchestrators >/dev/null
  # Losing the report cache must not bypass an open owner card.
  rm -f "$CEL_UPDATE_DIR/orch-stale-reported"
  _steward_stale_orchestrators >/dev/null
  assert_eq "$(_steward_rows)" "$rows"
  printf '{"id":"1700000000000000009","ts":"2026-11-02T00:00:00+00:00","kind":"resolution","ref":"1700000000000000001","by":"owner","to":"root","message":"answered"}\n' >> "$CEL_INBOX_DIR/alpha.jsonl"
  _steward_stale_orchestrators >/dev/null
  assert_contains "$(_stale_launch_message)" "bundle-orch runs an older launch line"
  rm -rf "$T"
}

test_steward_launch_card_does_not_hide_another_stale_agent() {
  _stale_launch_fixture
  SECOND_STALE_AGENT=1
  _steward_stale_orchestrators >/dev/null
  assert_contains "$(_stale_launch_message)" "bundle-orch runs an older launch line"
  assert_contains "$(_stale_launch_message)" "lone-orch runs an older launch line"
  _owner_card alpha 1700000000000000001 "Keep bundle-orch on its chosen model" "bundle-orch model choice"
  _steward_stale_orchestrators >/dev/null
  local message; message="$(_stale_launch_message)"
  assert_contains "$message" "lone-orch runs an older launch line"
  if [[ "$message" == *bundle-orch* ]]; then
    echo "covered agent remained in the active launch warning: $message"; return 1
  fi
  local rows; rows="$(_steward_rows)"
  _steward_stale_orchestrators >/dev/null
  assert_eq "$(_steward_rows)" "$rows"
  rm -rf "$T"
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
test_steward_launch_cleared_is_said_once_while_the_card_stays_open() {
  _stale_launch_fixture
  _legacy_stale_item 1690000000000000001
  _legacy_stale_item 1690000000000000002
  _legacy_stale_item 1690000000000000003
  _owner_card alpha 1700000000000000001 "Keep bundle-orch on its chosen model" "bundle-orch model choice"
  local j
  for j in 1 2 3 4 5; do _steward_stale_orchestrators >/dev/null; done
  assert_eq "$(_stale_cleared_count)" 1
  assert_eq "$(_inbox_open_fp alpha orch-stale steward root)" ""
  # a new difference, from an agent no card covers, is said again...
  SECOND_STALE_AGENT=1 _steward_stale_orchestrators >/dev/null
  assert_contains "$(_stale_launch_message)" "lone-orch runs an older launch line"
  # ...and when only the covered one is left, cleared once more - once
  for j in 1 2 3; do _steward_stale_orchestrators >/dev/null; done
  assert_eq "$(_stale_cleared_count)" 2
  assert_eq "$(_inbox_open_fp alpha orch-stale steward root)" ""
  rm -rf "$T"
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
  assert_eq "$(_inbox_open_fp alpha orch-stale steward root)" ""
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
  assert_eq "$(_inbox_open_fp alpha orch-stale steward root)" 1690000000000000001
  rm -rf "$T"
}

# --- routing ready tickets -------------------------------------------------
# A ready ticket's prefix names a repo, the repo names a product, and that
# product's orchestrator takes it directly; root is only the fallback.
_ready_route_fixture() { # <roster>
  _orch_fixture
  printf 'LINEAR_API_KEY=fixture-alpha\n' > "$T/alpha/env.local"
  : > "$T/sent"
  cmd_inbox() { printf '%s\n' "$2" >> "$T/sent"; }
  STUB_TICKET="${STUB_TICKET:-WG-1}"
  curl() {
    printf '{"data":{"issues":{"nodes":[{"identifier":"%s","title":"a thing"}]}}}' "$STUB_TICKET"
  }
}

test_ready_ticket_goes_to_the_product_orchestrator_that_owns_its_prefix() {
  _ready_route_fixture
  local out; out="$(_steward_ready_tickets "$LIVE_ROSTER")"
  assert_eq "$(cat "$T/sent")" "bundle-orch"
  assert_contains "$out" "bundle-orch"
  rm -rf "$T"
}

test_ready_ticket_falls_back_to_root_without_a_live_orchestrator() {
  _ready_route_fixture
  _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(cat "$T/sent")" "root"
  rm -rf "$T"
}

test_ready_ticket_with_an_unknown_prefix_goes_to_root() {
  STUB_TICKET=ABCD-9 _ready_route_fixture
  STUB_TICKET=ABCD-9 _steward_ready_tickets "$LIVE_ROSTER" >/dev/null
  assert_eq "$(cat "$T/sent")" "root"
  rm -rf "$T"
}

_ready_owner_fixture() {
  _orch_fixture
  sed -i 's/trigger_state: Ready/trigger_state: Todo/' "$T/alpha/workspace.yaml"
  printf 'LINEAR_API_KEY=fixture-alpha\n' > "$T/alpha/env.local"
  READY_OWNER_NODES='[{"identifier":"WG-1","title":"widget work","assignee":null,"state":{"name":"Todo","type":"unstarted"},"labels":{"nodes":[]}}]'
  curl() { jq -nc --argjson nodes "$READY_OWNER_NODES" '{data:{issues:{nodes:$nodes}}}'; }
}
_ready_owner_root_count() {
  jq -s '[.[] | select(.from == "steward" and .to == "root")] | length' "$CEL_INBOX_DIR/alpha.jsonl"
}

test_ready_owner_card_holds_and_rearms_without_waiting_for_window() {
  _ready_owner_fixture
  _owner_card alpha 1700000000000000001 "Restore Bundle solo agent through the gateway" "Main Bundle solo agent taking turns"
  _steward_ready_tickets "$ROSTER" >/dev/null
  _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(_ready_owner_root_count)" 0
  printf '{"id":"1700000000000000002","kind":"resolution","ref":"1700000000000000001","by":"owner","to":"root"}\n' >> "$CEL_INBOX_DIR/alpha.jsonl"
  _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(_ready_owner_root_count)" 1
  assert_contains "$(_root_mail)" 'WG-1'
  _owner_card alpha 1700000000000000003 "Restore bundle-orch" "bundle-orch is blocked"
  _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(_ready_owner_root_count)" 1
  printf '{"id":"1700000000000000004","kind":"resolution","ref":"1700000000000000003","by":"owner","to":"root"}\n' >> "$CEL_INBOX_DIR/alpha.jsonl"
  _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(_ready_owner_root_count)" 2
  _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(_ready_owner_root_count)" 2
  rm -rf "$T"
}

test_ready_owner_card_does_not_hide_other_products_or_workspaces() {
  _ready_owner_fixture
  READY_OWNER_NODES='[{"identifier":"WG-1","title":"widget"},{"identifier":"OT-2","title":"other product"}]'
  sed -i 's/{name: lone, repos: \[gadget\], orchestrator: manual}/{name: lone, repos: [gadget], orchestrator: auto}/' "$T/alpha/workspace.yaml"
  _owner_card alpha 1700000000000000001 "Restore Bundle solo agent" "bundle-orch taking turns"
  _owner_card beta 1700000000000000002 "Restore lone-orch" "lone-orch taking turns"
  _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(_ready_owner_root_count)" 1
  local mail; mail="$(_root_mail)"
  assert_contains "$mail" 'OT-2'
  if [[ "$mail" == *WG-1* ]]; then echo 'covered product was nudged'; return 1; fi
  rm -rf "$T"
}

test_ready_owner_card_keeps_ambiguous_and_unknown_ownership_actionable() {
  _ready_owner_fixture
  sed -i 's/prefix: OT/prefix: WG/' "$T/alpha/workspace.yaml"
  READY_OWNER_NODES='[{"identifier":"WG-1","title":"ambiguous owner"},{"identifier":"ABCD-9","title":"unknown owner"}]'
  _owner_card alpha 1700000000000000001 "Restore Bundle solo agent" "bundle-orch taking turns"
  _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(_ready_owner_root_count)" 2
  local mail; mail="$(_root_mail)"
  assert_contains "$mail" 'WG-1'
  assert_contains "$mail" 'ABCD-9'
  rm -rf "$T"
}

# --- who owns a Todo ticket ------------------------------------------------
# (1) a lane its repo declares; (2) an auto product's agent, as before;
# (3) a manual/none product with no owning lane: no nudge, and one left open
# from before is taken down once, saying why.
test_ready_ticket_of_a_manual_product_is_not_nudged_and_an_old_nudge_clears_once() {
  _ready_owner_fixture
  READY_OWNER_NODES='[{"identifier":"OT-1","title":"gadget work"}]'
  sed -i 's/{name: lone, repos: \[gadget\], orchestrator: manual}/{name: lone, repos: [gadget], orchestrator: auto}/' "$T/alpha/workspace.yaml"
  # nudged while lone was auto (its agent not running, so root got it)...
  _steward_ready_tickets "$ROSTER" >/dev/null
  local f="$CEL_INBOX_DIR/alpha.jsonl" id
  id="$(_inbox_open_fp alpha ready-OT-1 steward root)"
  [ -n "$id" ] || { echo 'no open nudge to start from'; return 1; }
  # ...then this box sets it manual: no nudge, and the old one goes, once
  printf 'products:\n  - {name: lone, orchestrator: manual}\n' > "$T/alpha/workspace.local.yaml"
  local j; for j in 1 2 3; do _steward_forget ready-OT-1; _steward_ready_tickets "$ROSTER" >/dev/null; done
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("steward: OT-1"))] | length' "$f")" 1
  assert_eq "$(_inbox_open_fp alpha ready-OT-1 steward root)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "resolution" and .ref == $i)] | length' "$f")" 1
  assert_eq "$(jq -rs '[.[] | select((.message // "") | startswith("cleared:")) | .message] | join("|")' "$f")" \
    "cleared: OT-1: lone is set to manual here; no agent owns its Todo tickets"
  rm -rf "$T"
}

test_ready_ticket_of_a_manual_product_follows_workspace_local_manual() {
  _ready_route_fixture
  STUB_TICKET=WG-1
  printf 'products:\n  - {name: bundle, orchestrator: manual}\n' > "$T/alpha/workspace.local.yaml"
  _steward_ready_tickets "$LIVE_ROSTER" >/dev/null
  assert_eq "$(cat "$T/sent")" ""
  rm -rf "$T"
}

test_ready_ticket_of_a_lane_owned_repo_goes_to_the_lane() {
  STUB_TICKET=OT-1 _ready_route_fixture
  sed -i 's/prefix: OT,/prefix: OT, lane: ui,/' "$T/alpha/workspace.yaml"
  local lane; lane="$(ws_repo_pr_owner "$T/alpha" gadget)"
  assert_eq "$lane" "lone-ui"
  # the lane is not running: its mailbox keeps the nudge, and root (lone is
  # manual) is told once per ticket, naming the lane and how to start it
  local real; real="$(declare -f cmd_inbox)"
  cmd_inbox() { printf '%s\n' "$2" >> "$T/sent"; printf '%s\n' "$3" >> "$T/msgs"; }
  STUB_TICKET=OT-1 _steward_ready_tickets "$ROSTER" >/dev/null
  _steward_forget ready-OT-1
  STUB_TICKET=OT-1 _steward_ready_tickets "$ROSTER" >/dev/null
  assert_eq "$(tr '\n' ' ' < "$T/sent")" "lone-ui root lone-ui "
  assert_contains "$(cat "$T/msgs")" "cel run solo --product lone --lane ui"
  eval "$real"
  rm -rf "$T"
}

# Nudges sent before they carried an fp are taken down too, to any
# recipient, matched on their own opening words - and only this ticket's.
test_ready_ticket_of_a_manual_product_clears_legacy_fpless_nudges_to_anyone() {
  _ready_owner_fixture
  READY_OWNER_NODES='[{"identifier":"OT-1","title":"gadget work"}]'
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  {
    printf '%s\n' '{"id":"1690000000000000001","to":"root","from":"steward","kind":"status","message":"steward: OT-1 is in '"'"'Todo'"'"' with no branch anywhere - gadget work"}'
    printf '%s\n' '{"id":"1690000000000000002","to":"lone-orch","from":"steward","kind":"status","message":"steward: OT-1 is in '"'"'Todo'"'"' with no branch anywhere - gadget work"}'
    printf '%s\n' '{"id":"1690000000000000003","to":"root","from":"steward","kind":"status","message":"steward: OT-10 is in '"'"'Todo'"'"' with no branch anywhere - other"}'
    printf '%s\n' '{"id":"1690000000000000004","to":"root","from":"someone","kind":"status","message":"steward: OT-1 is in '"'"'Todo'"'"' quoted"}'
  } >> "$f"
  local j; for j in 1 2 3; do _steward_ready_tickets "$ROSTER" >/dev/null; done
  assert_eq "$(jq -rs '[.[] | select(.kind == "resolution") | .ref] | sort | join(" ")' "$f")" \
    "1690000000000000001 1690000000000000002"
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("cleared:")) | select(.kind != "resolution")] | length' "$f")" 1
  # no new nudge: the three seeded lines are all there is
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("steward: OT-1 "))] | length' "$f")" 3
  rm -rf "$T"
}

# --- the review sweep finds the PRODUCT's orchestrator ---------------------
# A repo in a declared product has no orchestrator of its own, so the nudge
# goes to the product's orchestrator.
test_review_sweep_nudges_the_products_orchestrator() {
  _orch_fixture
  mkdir -p "$T/bin"
  : > "$T/prompts"
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s' '[{"number":7,"headRefName":"WG-1-x","headRefOid":"h7","reviewDecision":"APPROVED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","reviews":[{"state":"APPROVED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h7"}}]}]'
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
  PATH="$T/bin:$PATH" _steward_review_sweep "$LIVE_ROSTER" >/dev/null
  # mail to the PRODUCT's mailbox, never the member repo's
  assert_contains "$(cmd_inbox read --for bundle-orch --workspace alpha --all)" "#7"
  assert_eq "$(cmd_inbox count --for widget-orch --workspace alpha)" "0"
  rm -rf "$T"
}

# A DRAFT IS LEFT ALONE - by every sweep, the unticketed-branch reminder
# included.
test_review_sweep_never_nudges_about_a_draft() {
  _orch_fixture
  mkdir -p "$T/bin"
  : > "$T/prompts"
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s' '[{"number":8,"headRefName":"experiment/no-ticket","reviewDecision":"","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z"},
             {"number":9,"headRefName":"experiment/draft-no-ticket","reviewDecision":"APPROVED","isDraft":true,"statusCheckRollup":[{"conclusion":"FAILURE"}],"createdAt":"2020-01-01T00:00:00Z"}]'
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
  PATH="$T/bin:$PATH" _steward_review_sweep "$LIVE_ROSTER" >/dev/null
  # #9 is a draft: unticketed, approved AND red, and still not one word about it
  assert_eq "$(grep -c '#9' "$T/prompts" || true)" "0"
  rm -rf "$T"
}

# A PRODUCT HAS NO WORKERS. Its red or changes-requested PR goes to its own
# agent as a fix-it-on-the-branch finding: no worker lookup on the branch, and
# no "get a worker" or "restart the worker" remedy it cannot follow - even with
# an idle pane standing in some checkout of that branch.
test_review_sweep_routes_a_red_pr_to_its_agent_without_worker_remedies() {
  _orch_fixture
  mkdir -p "$T/bin" "$T/wt"
  local roster
  roster="$(printf '{"result":{"agents":[{"name":"bundle-orch","agent_status":"idle","pane_id":"w:p2"},{"name":"old-worker","agent_status":"idle","pane_id":"w:p3","cwd":"%s/wt"}]}}' "$T")"
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s' '[{"number":7,"headRefName":"WG-1-x","headRefOid":"h7","reviewDecision":"","isDraft":false,"statusCheckRollup":[{"conclusion":"FAILURE"}],"createdAt":"2020-01-01T00:00:00Z","reviews":[]},
             {"number":8,"headRefName":"WG-2-y","headRefOid":"h8","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","reviews":[{"state":"CHANGES_REQUESTED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h8"}}]}]'
SH
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/herdr.argv"
case "\$1 \$2" in
  "agent get") [ "\$3" = bundle-orch ] && exit 0 || exit 1 ;;
esac
exit 0
SH
  chmod +x "$T/bin/gh" "$T/bin/herdr"
  PATH="$T/bin:$PATH" _steward_review_sweep "$roster" >/dev/null
  local mail; mail="$(cmd_inbox read --for bundle-orch --workspace alpha --all)"
  assert_contains "$mail" "PR #7 on widget has FAILING checks on WG-1-x - a red gate is a finding: fix it on the branch and push." || { rm -rf "$T"; return 1; }
  assert_contains "$mail" "PR #8 on widget has changes requested at its current head - address them on WG-2-y, push, and ask its reviewer to re-review" || { rm -rf "$T"; return 1; }
  case "$mail" in *worker*|*delegate*|*nobody*) echo "worker remedy mailed to a product: $mail"; rm -rf "$T"; return 1 ;; esac
  # nobody's pane was read to decide who stands on the branch
  if grep -q '^agent read' "$T/herdr.argv" 2>/dev/null; then echo "review sweep read a worker pane"; rm -rf "$T"; return 1; fi
  rm -rf "$T"
}

# ---- orphaned test servers ---------------------------------------------------
# A test server whose worktree no longer has an agent holds a port and memory
# while nothing names it. The steward names it with pid and port,
# and reaps one older than an hour.
# Servers under CEL_ROOT are the box's own services and are never touched.
_orphan_fixture() { # <age-seconds>; sets ORPHAN_PID and stubs process listing
  ORPHAN_ROOT="$(mktemp -d)"
  export CEL_WORKTREE_ROOT="$ORPHAN_ROOT"
  ORPHAN_WT="$ORPHAN_ROOT/widget-WG-1-x"
  mkdir -p "$ORPHAN_WT"
  sleep 60 >/dev/null 2>&1 &
  ORPHAN_PID=$!
  ORPHAN_AGE="$1"
  _steward_server_procs() { printf '%s %s %s %s\n' "$ORPHAN_PID" "$ORPHAN_AGE" 4319 "$ORPHAN_WT"; }
}
_orphan_cleanup() { kill -9 "$ORPHAN_PID" 2>/dev/null || true; rm -rf "$ORPHAN_ROOT"; unset CEL_WORKTREE_ROOT; }

test_orphan_sweep_names_a_server_whose_worktree_has_no_agent() {
  _orphan_fixture 300
  local out; out="$(_steward_orphan_servers '{"result":{"agents":[]}}' 2>&1)"
  local alive=0; if kill -0 "$ORPHAN_PID" 2>/dev/null; then alive=1; fi
  _orphan_cleanup
  assert_contains "$out" "$ORPHAN_PID"
  assert_contains "$out" "4319"
  assert_eq "$alive" 1
}
test_orphan_sweep_reaps_a_server_older_than_an_hour() {
  _orphan_fixture 7200
  local out; out="$(_steward_orphan_servers '{"result":{"agents":[]}}' 2>&1)"
  # reap the signalled child, or kill -0 would still find the zombie
  wait "$ORPHAN_PID" 2>/dev/null || true
  local alive=0; if kill -0 "$ORPHAN_PID" 2>/dev/null; then alive=1; fi
  _orphan_cleanup
  assert_contains "$out" "reaped"
  assert_eq "$alive" 0
}
test_orphan_sweep_leaves_a_server_whose_worktree_still_has_an_agent() {
  _orphan_fixture 7200
  local roster out
  roster="$(printf '{"result":{"agents":[{"pane_id":"p1","agent_status":"idle","cwd":"%s"}]}}' "$ORPHAN_WT")"
  out="$(_steward_orphan_servers "$roster" 2>&1)"
  sleep 0.5
  local alive=0; if kill -0 "$ORPHAN_PID" 2>/dev/null; then alive=1; fi
  _orphan_cleanup
  assert_eq "$out" ""
  assert_eq "$alive" 1
}
test_orphan_sweep_never_touches_a_server_outside_the_worktree_root() {
  _orphan_fixture 7200
  _steward_server_procs() { printf '%s %s %s %s\n' "$ORPHAN_PID" 7200 4318 "$CEL_ROOT"; }
  local out; out="$(_steward_orphan_servers '{"result":{"agents":[]}}' 2>&1)"
  sleep 0.5
  local alive=0; if kill -0 "$ORPHAN_PID" 2>/dev/null; then alive=1; fi
  _orphan_cleanup
  assert_eq "$out" ""
  assert_eq "$alive" 1
}

# --- the steward says a thing once -------------------------------------------
# A condition that persists is ONE open item counting its repeats, never a
# fresh item per window, and the steward resolves it once the condition stops
# being true.
_rollup_fixture() { # a registry with one workspace and a sandbox mailbox
  source "$CEL_ROOT/lib/quota.sh"
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  # one profile routes to the provider under test - a dry provider nobody
  # routes to is deliberately NOT a blocker (see the test below)
  printf 'name: alpha\nworker_profiles:\n  cheap: {runtime: omp, model: deepseek/deepseek-chat}\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  export CEL_MANIFEST="$T/agents.yaml"
  printf 'providers:\n  deepseek:\n    balance: {unit: usd, floor: "1"}\n' > "$CEL_MANIFEST"
  QUOTA_REMAINING="-0.24"
  quota_remaining() { printf '%s' "$QUOTA_REMAINING"; }
  quota_vetoed() { awk -v r="$2" 'BEGIN { exit !(r+0 < 1) }'; }
  provider_get() { printf 'https://example.invalid/billing'; }
  _quota_key() { printf 'a-key'; }
}

# Three ticks with the window forced open: ONE open item, counted three times.
test_steward_raises_one_item_for_a_condition_that_persists() {
  _rollup_fixture
  local i
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_quota >/dev/null 2>&1; done
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_eq "$(printf '%s\n' "$open" | wc -l)" "1"
  assert_contains "$open" "×3"
  assert_contains "$open" "deepseek"
  rm -rf "$T"
}

# ...and when the credit comes back, the steward takes its own blocker down and
# says so, rather than leaving it open for a human to guess about.
test_steward_clears_a_condition_that_stopped_being_true() {
  _rollup_fixture
  _STEWARD_WINDOW=0 _steward_quota >/dev/null 2>&1
  QUOTA_REMAINING="42.00"
  _STEWARD_WINDOW=0 _steward_quota >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$mail" "cleared:"
  assert_contains "$mail" "deepseek"
  rm -rf "$T"
}

# A dry account that no profile routes to vetoes nothing, so it is not a
# blocker - and an item raised for it earlier is taken down.
test_steward_stays_quiet_about_a_dry_provider_nobody_routes_to() {
  _rollup_fixture
  _STEWARD_WINDOW=0 _steward_quota >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "deepseek"
  printf 'name: alpha\nworker_profiles:\n  cheap: {runtime: omp, model: openrouter/deepseek/deepseek-chat}\n' > "$T/alpha/workspace.yaml"
  _STEWARD_WINDOW=0 _steward_quota >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "no profile in alpha routes to it"
  rm -rf "$T"
}

# A STALLED WORKER item naming a pane that no longer exists on this box is
# one nobody can act on, so it is cleared.
test_steward_clears_a_stalled_item_whose_pane_is_gone() {
  _rollup_fixture
  local live dead
  live="$(cmd_inbox send root "STALLED WORKER WG-1 (w:alive): nothing has been written for 40m. branch x pushed=yes" \
    --from steward --kind blocked --fp stall-1 --workspace alpha 2>/dev/null)"
  dead="$(cmd_inbox send root "STALLED WORKER WG-2 (w:gone): nothing has been written for 40m. branch y pushed=yes" \
    --from steward --kind blocked --fp stall-2 --workspace alpha 2>/dev/null)"
  cat > "$T/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[{"workspace_id":"w"}]}}' ;;
  "pane list")      printf '{"result":{"panes":[{"pane_id":"w:alive"}]}}' ;;
  *) printf '{}' ;;
esac
SH
  chmod +x "$T/herdr"
  _STEWARD_HERDR="$T/herdr" _steward_clear_dead_panes >/dev/null 2>&1
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_contains "$open" "WG-1"
  ! printf '%s' "$open" | grep -q "WG-2" || { echo "item for a pane that is gone stayed open"; rm -rf "$T"; return 1; }
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared: pane gone"
  rm -rf "$T"
}

# herdr unreachable is not evidence that every pane died.
test_steward_clears_no_panes_when_herdr_is_unreachable() {
  _rollup_fixture
  cmd_inbox send root "STALLED WORKER WG-2 (w:gone): stalled" \
    --from steward --kind blocked --fp stall-2 --workspace alpha >/dev/null 2>&1
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/herdr"; chmod +x "$T/herdr"
  _STEWARD_HERDR="$T/herdr" _steward_clear_dead_panes >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "WG-2"
  rm -rf "$T"
}

# --- the plane is behind its own main ----------------------------------------
# On a box that tracks main, "a new release is out" never fires: main moves
# past the newest tag and the tag does not. The steward says the same sentence
# about COMMITS - once, rolled up, and taken down again when the box catches up.
_update_rollup_fixture() { # a registry, a mailbox, and a checkout behind origin
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  export CEL_UPDATE_DIR="$T/update" CEL_CONFIG_FILE="$T/config.yaml"
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  printf 'update:\n  channel: main\n' > "$CEL_CONFIG_FILE"

  git init -q --bare "$T/origin.git"
  git init -q -b main "$T/root"
  git -C "$T/root" config user.email t@example.com
  git -C "$T/root" config user.name tester
  printf '0.2.0\n' > "$T/root/VERSION"
  git -C "$T/root" add -A
  git -C "$T/root" commit -qm 'release 0.2.0'
  git -C "$T/root" tag v0.2.0
  printf 'later\n' > "$T/root/AFTER"
  git -C "$T/root" add -A
  git -C "$T/root" commit -qm 'after the release'
  git -C "$T/root" remote add origin "$T/origin.git"
  git -C "$T/root" push -q origin main --tags
  git -C "$T/root" reset -q --hard v0.2.0
  CEL_ROOT="$T/root"
}

test_steward_says_new_commits_on_main_once_as_a_status_line() {
  local keep="$CEL_ROOT"
  _update_rollup_fixture
  _steward_update_check >/dev/null 2>&1
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'new commits on celestial main')" "1" || { CEL_ROOT="$keep"; rm -rf "$T"; return 1; }
  assert_contains "$mail" "1 new commits on celestial main" || { CEL_ROOT="$keep"; rm -rf "$T"; return 1; }
  # nobody has to answer it: it is not sitting in root's open list
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" "" || { CEL_ROOT="$keep"; rm -rf "$T"; return 1; }

  git -C "$T/root" fetch -q origin main
  git -C "$T/root" reset -q --hard origin/main
  _steward_update_check >/dev/null 2>&1
  [ -f "$CEL_UPDATE_DIR/available" ] && { echo "marker survived a box level with main"; CEL_ROOT="$keep"; rm -rf "$T"; return 1; }
  CEL_ROOT="$keep"
  rm -rf "$T"
}

# --- memory: the steward says something before the box does -------------------
# A runaway test server or a forgotten session is invisible until something
# is killed - and then the kernel picks what dies, not whatever was
# expendable. These two sweeps warn first, and neither of them kills
# anything: the steward reports, the orchestrator decides.
# The box's herdr is never asked (its pane list feeds the orphan sweep): a
# herdr that does not answer, as on a box with none.
_steward_no_herdr() {
  mkdir -p "$T/nohost-bin"
  printf '#!/bin/sh\nexit 1\n' > "$T/nohost-bin/herdr"; chmod +x "$T/nohost-bin/herdr"
  PATH="$T/nohost-bin:$PATH"
}
_mem_steward_fixture() { # <total-kb> <available-kb>
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha/.cel" "$T/alpha/products/bundle" "$T/inbox"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}, {name: gadget}]\nproducts:\n  - name: bundle\n    repos: [widget, gadget]\n' \
    > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  printf 'MemTotal:       %s kB\nMemAvailable:   %s kB\n' "$1" "$2" > "$T/meminfo"
  export CEL_MEMINFO="$T/meminfo"
  _steward_no_herdr
  # The walk itself is proved in tests/memory.test.sh against a real process;
  # here the question is which directory the steward attributes to whom.
  mem_tree_snapshot() { :; }
  mem_tree_snapshot_clear() { :; }
  mem_tree_rss_mb() {
    case "$1" in
      *products/bundle*)    printf 800 ;;
      *) printf 0 ;;
    esac
  }
}

# 1.2 GB of 24 available is minutes from the kernel choosing what dies. One
# blocked item, naming the trees big enough to be worth doing something about.
test_steward_raises_one_blocker_when_the_box_runs_out_of_memory() {
  _mem_steward_fixture 25165824 1258291
  export CEL_SERVE_STATE="$T/serve" CEL_SERVE_PROC_DATA='' CEL_SERVE_SYSTEMCTL="$T/serve-systemctl" CEL_SERVE_CGROUP_ROOT="$T/cgroup"
  mkdir -p "$CEL_SERVE_STATE" "$T/cgroup/app/cel-serve-preview-demo.service"
  printf '%s\n' '{"name":"preview-demo","unit":"cel-serve-preview-demo","owner":"bundle-orch","workspace":"alpha","started_at":100,"ttl_seconds":3600,"last_request_at":100,"port":8080}' > "$CEL_SERVE_STATE/preview-demo.json"
  printf '%s\n' "$((880 * 1048576))" > "$T/cgroup/app/cel-serve-preview-demo.service/memory.current"
  # a fixture user manager: each unit's cgroup under /app, and no running
  # unit of its own for the unledgered pass to find
  printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *.service) printf "Id=%%s\\nControlGroup=/app/%%s\\n\\n" "$a" "$a";; esac; done\n' > "$CEL_SERVE_SYSTEMCTL"
  chmod +x "$CEL_SERVE_SYSTEMCTL"
  local i
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_memory >/dev/null 2>&1; done
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_eq "$(printf '%s\n' "$open" | grep -c 'box memory low')" "1"
  assert_contains "$open" "1.2G of 24G available"
  assert_contains "$open" "bundle-orch 800M"
  assert_contains "$open" "Top servers: preview-demo 880M"
  rm -rf "$T"
}

# HYSTERESIS, deliberately: raised under 10% and cleared over 15%, so a box
# hovering on one threshold does not post and resolve the same item every tick.
test_steward_clears_the_memory_blocker_only_when_headroom_really_returns() {
  _mem_steward_fixture 25165824 1258291
  _STEWARD_WINDOW=0 _steward_memory >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "box memory low"
  # 12%: above the raise threshold, below the clear one - the item stands
  printf 'MemTotal:       25165824 kB\nMemAvailable:   3019898 kB\n' > "$T/meminfo"
  _STEWARD_WINDOW=0 _steward_memory >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "box memory low"
  # 20%: gone, and said to have gone
  printf 'MemTotal:       25165824 kB\nMemAvailable:   5033164 kB\n' > "$T/meminfo"
  _STEWARD_WINDOW=0 _steward_memory >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared:"
  rm -rf "$T"
}

# A box that cannot be measured is not a box in crisis: the sweep says nothing
# rather than raising a blocker about 0 MB of 0 MB.
test_steward_says_nothing_about_a_box_it_cannot_measure() {
  _mem_steward_fixture 25165824 1258291
  export CEL_MEMINFO=/nonexistent/meminfo
  local out
  out="$(_STEWARD_WINDOW=0 _steward_memory 2>&1)"
  assert_eq "$out" ""
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  rm -rf "$T"
}

# --- the subscriptions the fleet actually runs on ----------------------------
# A Claude or Codex window at 100% stops every worker on that account. The
# sweep speaks ONCE per account per tick, rolled up like every other steward
# condition.
_sub_fixture() { # <five-hour-pct>
  source "$CEL_ROOT/lib/quota.sh"
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  SUB_PCT="$1"
  _subscription_accounts() { printf 'claude\ta1b2c3\tfixture-token\n'; }
  subscription_usage() {
    jq -nc --argjson p "$SUB_PCT" \
      '{provider: "claude", account: "a1b2c3",
        windows: [{name: "5h", used_pct: $p, resets_at: "2099-09-18T09:00:00Z"}],
        extra: {state: "enabled", reason: ""}}'
  }
}

test_steward_warns_once_about_a_subscription_window_over_the_threshold() {
  _sub_fixture 85
  # Three ticks, the real dedup window: the steward says it ONCE. A window
  # that sits at 85% for a morning is one fact, not one fact every five
  # minutes, and the mailbox is what an operator actually reads.
  local i
  for i in 1 2 3; do _steward_subscriptions >/dev/null 2>&1; done
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'subscription a1b2c3')" "1"
  assert_contains "$mail" "claude"
  assert_contains "$mail" "85%"
  rm -rf "$T"
}

test_steward_blocks_on_a_subscription_window_at_a_hundred() {
  _sub_fixture 100
  _steward_subscriptions >/dev/null 2>&1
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
  _steward_subscriptions >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "claude"
  SUB_PCT=40
  _steward_subscriptions >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared:"
  rm -rf "$T"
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
  SVC_PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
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

test_steward_raises_one_blocker_after_two_down_ticks_and_clears_it() {
  _svc_steward_fixture
  _steward_services >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  _steward_services >/dev/null 2>&1
  local open; open="$(cmd_inbox open --for root --workspace alpha --json)"
  assert_contains "$open" "builder"
  assert_eq "$(printf '%s\n' "$open" | wc -l | tr -d ' ')" 1
  # a third down tick rolls up onto the same item rather than posting a second
  _steward_services >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | wc -l | tr -d ' ')" 1
  # back up: the item is resolved, because an item nobody takes down is how a
  # mailbox fills with conditions that stopped being true days ago
  ( cd "$T/alpha" && exec python3 -m http.server "$SVC_PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
  SVC_PID=$!
  local i; for i in $(seq 1 20); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$SVC_PORT/" && break; sleep 0.3; done
  _steward_services >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  kill "$SVC_PID" 2>/dev/null
  rm -rf "$T"
}

# `restart: auto` means the steward tries the obvious thing once before it
# wakes anyone, and SAYS it tried - a blocker that hides an action taken on
# the operator's behalf is worse than no automation.
test_steward_restarts_an_auto_service_once_before_raising() {
  _svc_steward_fixture auto
  _steward_services >/dev/null 2>&1
  _steward_services >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha --json)" "restarted"
  assert_eq "$(grep -c 'pane split' "$T/calls")" 1
  # and not again on the next tick: one restart per condition, not per tick
  _steward_services >/dev/null 2>&1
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

# THE QUEUE IS VISIBLE OR IT IS A HANG. With one suite running at a time, a
# worker whose gate is waiting looks exactly like a worker that died. A suite
# held far longer than any suite takes is the one case worth a word to root.
# The steward never kills it: it says who has it and for how long.
#
# Who has it is the KERNEL's answer: /proc/locks and the holder's fdinfo,
# never the lock file's first line, which is only what the last tests/run.sh
# wrote. A real process holds the real fixture lock, so "is it held at all"
# is the kernel's answer too; a fixture /proc ($CEL_SERVE_PROC_ROOT) says who
# holds it, since when, and where.
_suite_lock_fixture() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha/.cel" "$T/beta/.cel" "$T/inbox"
  # two workspaces, alpha first: root of the FIRST one hears about a box-wide
  # lock, never root of every one
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}]\n' > "$T/alpha/workspace.yaml"
  printf 'name: beta\nrepos: [{name: gadget}]\n' > "$T/beta/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  export CEL_SUITE_LOCK="$T/suite.lock"
  export CEL_SERVE_PROC_ROOT="$T/proc"
  mkdir -p "$T/proc" "$T/elsewhere"
  printf 'cpu  1 2 3 4\nbtime %s\n' "$(( $(date +%s) - 864000 ))" > "$T/proc/stat"
  : > "$T/proc/locks"
}

_suite_lock_hold() { # -> sets holder: a live process holding the real fixture lock
  # `exec` so the holder IS the process the test kills: a shell that forks a
  # sleep leaves the sleep holding the inherited descriptor after the shell dies
  ( flock 9; exec sleep 30 ) 9>>"$CEL_SUITE_LOCK" &
  holder=$!
  local i=0
  while flock -n "$CEL_SUITE_LOCK" -c true >/dev/null 2>&1; do sleep 0.1; i=$((i+1)); [ "$i" -lt 50 ] || break; done
}
_suite_lock_free() { kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; }

# The lock as the kernel names it - "maj:min:inode" - taken from the kernel's
# own /proc/locks line for the real hold.
_suite_lock_key() {
  local ino; ino="$(stat -c %i "$CEL_SUITE_LOCK")"
  awk -v i="$ino" '{ k = ($2 == "->") ? $7 : $6; n = split(k, a, ":"); if (n == 3 && a[3] == i) { print k; exit } }' /proc/locks
}
# SL_TYPE (default FLOCK) and SL_KEY (default the kernel's maj:min:ino) override
# the lock line the fixture fdinfo and /proc/locks carry.
_suite_lock_proc() { # <pid> <started-secs-ago> <cwd> <argv...> - a fixture process holding the lock on fd 3
  local pid="$1" ago="$2" cwd="$3" d="$CEL_SERVE_PROC_ROOT/$1" clk btime; shift 3
  clk="$(getconf CLK_TCK)"
  btime="$(awk '/^btime/ {print $2}' "$CEL_SERVE_PROC_ROOT/stat")"
  mkdir -p "$d/fd" "$d/fdinfo"
  printf '%s (%s) S 1 %s 0 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 %s 0 0\n' \
    "$pid" "${1##*/}" "$pid" "$(( ($(date +%s) - ago - btime) * clk ))" > "$d/stat"
  printf '%s\n' "${1##*/}" > "$d/comm"
  printf '%s\0' "$@" > "$d/cmdline"
  ln -sfn "$cwd" "$d/cwd"
  ln -sfn "$(readlink -f "$CEL_SUITE_LOCK")" "$d/fd/3"
  printf 'pos:\t0\nflags:\t02102001\nlock:\t1: %s  ADVISORY  WRITE %s %s 0 EOF\n' "${SL_TYPE:-FLOCK}" "$pid" "${SL_KEY:-$(_suite_lock_key)}" > "$d/fdinfo/3"
}
_suite_lock_kernel_lists() { # <pid> [->] - a /proc/locks line for the lock, a waiter's with ->
  printf '1: %s%s  ADVISORY  WRITE %s %s 0 EOF\n' "${2:+$2 }" "${SL_TYPE:-FLOCK}" "$1" "${SL_KEY:-$(_suite_lock_key)}" >> "$CEL_SERVE_PROC_ROOT/locks"
}
_suite_lock_start_of() { # <pid> -> its start tick in the fixture /proc, as tests/run.sh records it
  local s; s="$(cat "$CEL_SERVE_PROC_ROOT/$1/stat")"; s="${s##*) }"
  printf '%s' "$(printf '%s\n' "$s" | awk '{print $20}')"
}
_suite_lock_record() { # <pid> <start> - the holder record tests/run.sh writes
  printf 'pid=%s\nstart=%s\nagent=beta-orch\nworkspace=beta\nworktree=/w/beta-checkout\nfiles=gc.test.sh steward.test.sh\nsince=%s\n' \
    "$1" "$2" "$(( $(date +%s) - 31 * 60 ))" > "$CEL_SUITE_LOCK.holder"
}

test_steward_reports_a_suite_lock_held_past_the_warning_and_clears_it() {
  _suite_lock_fixture
  local holder; _suite_lock_hold
  _suite_lock_proc "$holder" $((31 * 60)) "$T/elsewhere" sleep 30
  _suite_lock_kernel_lists "$holder"

  # three ticks, one item: a suite that will take an hour is still there in
  # five minutes and does not need saying again
  local j
  for j in 1 2 3; do _steward_suite_lock >/dev/null 2>&1; done
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'suite lock held' || true)" "1"
  assert_contains "$mail" "by pid $holder (sleep 30) in $T/elsewhere"
  # no holder record, in no workspace: root of the first workspace only
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" ""
  assert_contains "$mail" "31m"

  _suite_lock_free
  _steward_suite_lock >/dev/null 2>&1
  _steward_suite_lock >/dev/null 2>&1
  mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$mail" "cleared: the suite lock is free again"
  # one word for one change, however many ticks see it free
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'cleared: ' || true)" "1"
  assert_eq "$(_inbox_open_fp alpha suite-lock steward root)" ""
  rm -rf "$T"
}

# A suite that has been running for four minutes is a suite. Nothing is said
# about it, or the sweep is noise every tick on a box doing its job - however
# old the lock file's own contents and mtime are.
test_steward_says_nothing_about_a_suite_lock_held_for_a_normal_run() {
  _suite_lock_fixture
  local holder; _suite_lock_hold
  printf '4194303 06:45 /w/old-checkout\n' > "$CEL_SUITE_LOCK"
  touch -d '18 hours ago' "$CEL_SUITE_LOCK"
  _suite_lock_proc "$holder" $((4 * 60)) "$T/elsewhere" bash tests/run.sh
  _suite_lock_kernel_lists "$holder"
  _steward_suite_lock >/dev/null 2>&1
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" ""
  _suite_lock_free
  rm -rf "$T"
}

# WHO, WHERE, DOING WHAT - AND TOLD TO THEM. The runner leaves a holder record
# beside the lock; the alert names the agent, its worktree and what it is
# running, goes to that agent's own mailbox, and root of the box's first
# workspace hears it once. The clear goes to the same two. The runner takes
# the lock with a `flock` child that exits at once, so /proc/locks lists that
# dead pid: the runner is found by the descriptor it holds.
test_steward_names_the_suite_lock_holder_and_tells_it_and_root_once() {
  _suite_lock_fixture
  local holder; _suite_lock_hold
  _suite_lock_proc "$holder" $((32 * 60)) /w/beta-checkout bash tests/run.sh gc.test.sh steward.test.sh
  _suite_lock_kernel_lists 4194302
  _suite_lock_record "$holder" "$(_suite_lock_start_of "$holder")"
  local j
  for j in 1 2 3; do _steward_suite_lock >/dev/null 2>&1; done
  local own root_a root_b
  own="$(cmd_inbox read --for beta-orch --workspace beta --all)"
  root_a="$(cmd_inbox read --for root --workspace alpha --all)"
  root_b="$(cmd_inbox read --for root --workspace beta --all)"
  assert_eq "$(printf '%s\n' "$own" | grep -c 'suite lock held' || true)" "1"
  assert_contains "$own" "beta-orch (pid $holder)"
  assert_contains "$own" "/w/beta-checkout"
  assert_contains "$own" "gc.test.sh steward.test.sh"
  # the record's own word for when it took the lock: it queued first
  assert_contains "$own" "31m"
  assert_eq "$(printf '%s\n' "$root_a" | grep -c 'suite lock held' || true)" "1"
  assert_contains "$root_a" "beta-orch"
  assert_contains "$root_a" "/w/beta-checkout"
  assert_eq "$root_b" ""

  _suite_lock_free
  _steward_suite_lock >/dev/null 2>&1
  _steward_suite_lock >/dev/null 2>&1
  own="$(cmd_inbox read --for beta-orch --workspace beta --all)"
  root_a="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$own" | grep -c 'cleared: the suite lock is free again' || true)" "1"
  assert_eq "$(printf '%s\n' "$root_a" | grep -c 'cleared: the suite lock is free again' || true)" "1"
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" ""
  assert_eq "$(_inbox_open_fp beta suite-lock steward beta-orch)" ""
  assert_eq "$(_inbox_open_fp alpha suite-lock steward root)" ""
  rm -rf "$T"
}

# A RECORD FOR A DIFFERENT PROCESS NAMES NOBODY. A record left by a killed run
# can carry a pid the kernel has since handed to the current holder; its start
# time then disagrees, the alert falls back to the process itself, and the
# record - whose run is gone - is dropped.
test_steward_ignores_a_suite_lock_holder_record_for_a_reused_pid() {
  _suite_lock_fixture
  local holder; _suite_lock_hold
  _suite_lock_proc "$holder" $((31 * 60)) "$T/elsewhere" sleep 30
  _suite_lock_kernel_lists "$holder"
  _suite_lock_record "$holder" 1
  _steward_suite_lock >/dev/null 2>&1
  local root_a; root_a="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$root_a" "by pid $holder (sleep 30)"
  case "$root_a" in *beta-orch*) echo "a stale record named an agent"; _suite_lock_free; rm -rf "$T"; return 1;; esac
  assert_eq "$(cmd_inbox read --for beta-orch --workspace beta --all)" ""
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" ""
  [ ! -e "$CEL_SUITE_LOCK.holder" ] || { echo "a record for a gone run was kept"; _suite_lock_free; rm -rf "$T"; return 1; }
  _suite_lock_free
  rm -rf "$T"
}

# THE FILE IS NOT THE HOLDER (2026-11-19). The lock file named a pid that no
# longer existed and its mtime was eighteen hours old - "held 1083m by pid
# 3632120 (worktree unknown)" - while the lock was really held by another
# tool's `flock <lockfile> bun test`, started minutes before. The alert names
# the live holder, dated from its start; the dead pid's record is dropped and
# a waiter in /proc/locks is not taken for the holder.
test_steward_names_the_live_suite_lock_holder_not_the_stale_pid_in_the_file() {
  _suite_lock_fixture
  local holder; _suite_lock_hold
  printf '4194303 06:45 /w/old-checkout\n' > "$CEL_SUITE_LOCK"
  touch -d '18 hours ago' "$CEL_SUITE_LOCK"
  _suite_lock_record 4194303 777
  _suite_lock_proc "$holder" $((40 * 60)) "$T/elsewhere" flock "$CEL_SUITE_LOCK" bun test
  _suite_lock_kernel_lists 4194301 '->'
  _suite_lock_kernel_lists "$holder"
  _steward_suite_lock >/dev/null 2>&1
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$mail" "by pid $holder (flock $CEL_SUITE_LOCK bun test) in $T/elsewhere"
  assert_contains "$mail" "held 40m"
  case "$mail" in *4194303*|*4194301*|*old-checkout*|*beta-orch*) echo "the alert named a holder that is not holding: $mail"; _suite_lock_free; rm -rf "$T"; return 1;; esac
  [ ! -e "$CEL_SUITE_LOCK.holder" ] || { echo "a record for a gone run was kept"; _suite_lock_free; rm -rf "$T"; return 1; }
  _suite_lock_free
  rm -rf "$T"
}

# ONLY A FLOCK BLOCKS `flock -n`. A POSIX (fcntl) or OFD lock on the same
# inode is somebody else's business: listed first, with an older process
# behind it, it is still not the holder.
test_steward_ignores_a_posix_lock_on_the_suite_lock_inode() {
  _suite_lock_fixture
  local holder; _suite_lock_hold
  SL_TYPE=POSIX _suite_lock_proc 4194300 $((90 * 60)) "$T/elsewhere" python3 fcntl-locker
  SL_TYPE=POSIX _suite_lock_kernel_lists 4194300
  _suite_lock_proc "$holder" $((35 * 60)) "$T/elsewhere" flock "$CEL_SUITE_LOCK" bun test
  _suite_lock_kernel_lists "$holder"
  _steward_suite_lock >/dev/null 2>&1
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$mail" "held 35m by pid $holder (flock"
  case "$mail" in *4194300*|*fcntl-locker*) echo "a POSIX lock was taken for the holder: $mail"; _suite_lock_free; rm -rf "$T"; return 1;; esac
  _suite_lock_free
  rm -rf "$T"
}

# THE FILE IS ITS INODE AND ITS PATH, NOT stat's st_dev. On btrfs subvolumes
# and overlayfs st_dev is not the s_dev the kernel prints in /proc/locks and
# fdinfo; the holder is still the process whose descriptor on the lock file's
# path shows a FLOCK on its inode - with the kernel's device, whatever it is.
test_steward_finds_the_suite_lock_holder_when_st_dev_differs_from_the_kernels() {
  _suite_lock_fixture
  local holder; _suite_lock_hold
  local key="fd:07:$(stat -c %i "$CEL_SUITE_LOCK")"
  SL_KEY="$key" _suite_lock_proc "$holder" $((33 * 60)) "$T/elsewhere" flock "$CEL_SUITE_LOCK" bun test
  SL_KEY="$key" _suite_lock_kernel_lists "$holder"
  _steward_suite_lock >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "held 33m by pid $holder (flock"
  # and with /proc/locks naming only a pid that is gone (a runner's own
  # short-lived `flock`), the descriptor on the path finds it all the same
  : > "$CEL_SERVE_PROC_ROOT/locks"; SL_KEY="$key" _suite_lock_kernel_lists 4194302
  assert_eq "$(suite_lock_live_holder "$CEL_SUITE_LOCK" "$CEL_SERVE_PROC_ROOT")" "$holder $(_suite_lock_start_of "$holder")"
  _suite_lock_free
  rm -rf "$T"
}

# A HOLDER THAT IS NOT A SUITE STILL HAS AN OWNER: the agent whose directory
# it runs in (_serve_dir_owner), told alongside root.
test_steward_tells_the_owner_of_a_foreign_suite_lock_holders_directory() {
  _suite_lock_fixture
  mkdir -p "$T/beta/repos/gadget"
  local owner; owner="$(_serve_dir_owner "$T/beta/repos/gadget")"
  assert_eq "$owner" "beta gadget-orch"
  local holder; _suite_lock_hold
  _suite_lock_proc "$holder" $((35 * 60)) "$T/beta/repos/gadget" flock "$CEL_SUITE_LOCK" bun test
  _suite_lock_kernel_lists "$holder"
  local j
  for j in 1 2; do _steward_suite_lock >/dev/null 2>&1; done
  local own root_a
  own="$(cmd_inbox read --for gadget-orch --workspace beta --all)"
  root_a="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$own" | grep -c 'suite lock held' || true)" "1"
  assert_contains "$own" "by pid $holder (flock $CEL_SUITE_LOCK bun test) in $T/beta/repos/gadget"
  assert_contains "$own" "no tests/run.sh holder record"
  assert_eq "$(printf '%s\n' "$root_a" | grep -c 'suite lock held' || true)" "1"
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" ""
  _suite_lock_free
  _steward_suite_lock >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for gadget-orch --workspace beta --all)" "cleared: the suite lock is free again"
  assert_eq "$(_inbox_open_fp beta suite-lock steward gadget-orch)" ""
  rm -rf "$T"
}

# NOBODY HOLDING IT IS NOTHING TO SAY, whatever the file still says: a pid,
# an eighteen-hour-old mtime, a record for a run that is gone (dropped).
test_steward_says_nothing_when_nobody_holds_the_suite_lock() {
  _suite_lock_fixture
  printf '4194303 06:45 /w/old-checkout\n' > "$CEL_SUITE_LOCK"
  touch -d '18 hours ago' "$CEL_SUITE_LOCK"
  _suite_lock_record 4194303 777
  _steward_suite_lock >/dev/null 2>&1
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" ""
  assert_eq "$(cmd_inbox read --for beta-orch --workspace beta --all)" ""
  [ ! -e "$T/state.suite-lock" ] || { echo "a free lock left an alert marker"; rm -rf "$T"; return 1; }
  [ ! -e "$CEL_SUITE_LOCK.holder" ] || { echo "a record for a gone run was kept"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A HOLDER THAT STARTED BEFORE THE LOCK WAS FREE did not hold it then: it is
# dated from when the steward first saw it holding, not from its start.
test_steward_dates_a_suite_lock_hold_from_first_sight_when_the_holder_queued() {
  _suite_lock_fixture
  : > "$CEL_SUITE_LOCK"
  _steward_suite_lock >/dev/null 2>&1      # a tick that saw the lock free
  local holder; _suite_lock_hold
  _suite_lock_proc "$holder" $((120 * 60)) "$T/elsewhere" flock "$CEL_SUITE_LOCK" bun test
  _suite_lock_kernel_lists "$holder"
  _steward_suite_lock >/dev/null 2>&1
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" ""
  # with no earlier look, its start is the best word there is
  rm -f "$T/state.suite-holder"
  _steward_suite_lock >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "held 120m by pid $holder"
  _suite_lock_free
  rm -rf "$T"
}

# AN OLDER STEWARD told root in every workspace and left an empty marker. A
# raise that lands while it is still held must not forget those recipients:
# when the lock frees, every one of the old items comes down.
test_steward_clears_every_workspace_an_older_steward_told_about_the_suite_lock() {
  _suite_lock_fixture
  local holder; _suite_lock_hold
  _suite_lock_proc "$holder" $((31 * 60)) "$T/elsewhere" sleep 30
  _suite_lock_kernel_lists "$holder"
  local ws
  for ws in alpha beta; do _steward_raise "$ws" suite-lock status "steward: suite lock held 31m by pid 1 (worktree x)"; done
  : > "$T/state.suite-lock"
  _steward_suite_lock >/dev/null 2>&1
  _suite_lock_free
  _steward_suite_lock >/dev/null 2>&1
  for ws in alpha beta; do
    assert_eq "$(_inbox_open_fp "$ws" suite-lock steward root)" ""
    assert_contains "$(cmd_inbox read --for root --workspace "$ws" --all)" "cleared: the suite lock is free again"
  done
  rm -rf "$T"
}

# --- the orphan sweep ---------------------------------------------------------

# The memory sweep groups by pane, so watchers, fixtures and shells with no
# pane at all never appear in it. The orphan sweep reaps them and says so
# ONCE - one rolled-up line, never one item per pid, or root's mailbox becomes
# the litter.
_orphan_steward_fixture() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
  mkdir -p "$T/alpha" "$T/inbox" "$T/proc"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}]\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  export CEL_PROC="$T/proc" CEL_ORPHAN_GRACE=1
  _steward_no_herdr
}

test_steward_reaps_orphans_and_reports_one_rolled_up_line() {
  _orphan_steward_fixture
  local w f
  sleep 60 & w=$!
  sleep 60 & f=$!
  mkdir -p "$T/proc/$w" "$T/proc/$f"
  printf 'Name:\tbash\nPPid:\t1\nUid:\t%s\t%s\t%s\t%s\nVmRSS:\t8000 kB\n' \
    "$(id -u)" "$(id -u)" "$(id -u)" "$(id -u)" > "$T/proc/$w/status"
  ln -sfn "$T" "$T/proc/$w/cwd"
  printf 'cel\0inbox\0watch\0--for\0root\0' > "$T/proc/$w/cmdline"
  printf 'Name:\tsh\nPPid:\t1\nUid:\t%s\t%s\t%s\t%s\nVmRSS:\t2000 kB\n' \
    "$(id -u)" "$(id -u)" "$(id -u)" "$(id -u)" > "$T/proc/$f/status"
  ln -sfn "$T/gone" "$T/proc/$f/cwd"
  printf '/bin/sh\0%s/gone/bin/long-running\0' "$T" > "$T/proc/$f/cmdline"

  local out; out="$(_steward_orphans 2>&1)"
  assert_contains "$out" "reaped 2 orphans (1 watcher, 1 fixture)"
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'reaped 2 orphans')" "1"
  kill -9 "$w" "$f" 2>/dev/null || true
  rm -rf "$T"
}

# NOTHING TO SAY IS SAID BY SAYING NOTHING. A sweep that posts "reaped 0" every
# five minutes is the noise this whole file was written to stop.
test_steward_orphan_sweep_is_silent_when_it_reaped_nothing() {
  _orphan_steward_fixture
  local out; out="$(_steward_orphans 2>&1)"
  assert_eq "$out" ""
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" ""
  rm -rf "$T"
}

_orphan_watcher_proc() { # one live process the fixture /proc calls a reparented watcher
  local w
  sleep 60 & w=$!
  mkdir -p "$T/proc/$w"
  printf 'Name:\tbash\nPPid:\t1\nUid:\t%s\t%s\t%s\t%s\nVmRSS:\t%s kB\n' \
    "$(id -u)" "$(id -u)" "$(id -u)" "$(id -u)" "${1:-8000}" > "$T/proc/$w/status"
  ln -sfn "$T" "$T/proc/$w/cwd"
  printf 'cel\0inbox\0watch\0--for\0root\0' > "$T/proc/$w/cmdline"
}

# THE ORPHANS ARE THE BOX'S. Said in every workspace, root read each reap
# four times; it goes to the first registered workspace only.
test_steward_reports_orphan_reaps_once_per_box() {
  _orphan_steward_fixture
  mkdir -p "$T/beta"
  printf 'name: beta\nrepos: [{name: gizmo}]\n' > "$T/beta/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  _orphan_watcher_proc
  _steward_orphans >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "reaped 1 orphan (1 watcher)"
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" ""
  rm -rf "$T"
}

# AND ONLY WHEN IT CHANGES. Another reap of the same shape - whatever its size -
# says nothing new; a reap of a different shape does.
test_steward_reports_an_unchanged_orphan_reap_once() {
  _orphan_steward_fixture
  _orphan_watcher_proc 8000
  _steward_orphans >/dev/null 2>&1
  rm -rf "$T/proc"; mkdir -p "$T/proc"
  _orphan_watcher_proc 3000
  _steward_orphans >/dev/null 2>&1
  assert_eq "$(_steward_rows)" "1"
  rm -rf "$T/proc"; mkdir -p "$T/proc"
  _orphan_watcher_proc; _orphan_watcher_proc
  _steward_orphans >/dev/null 2>&1
  assert_eq "$(_steward_rows)" "2"
  assert_contains "$(jq -r 'select(.from == "steward") | .message' "$CEL_INBOX_DIR/alpha.jsonl" | tail -n1)" "reaped 2 orphans (2 watchers) - "
  rm -rf "$T"
}

# Orphans have no pane to be named under, so the largest-trees line counts
# them as one tree of their own.
test_steward_memory_trees_include_the_orphans_as_one_tree() {
  _mem_steward_fixture 25165824 1258291
  orphans_list() { printf 'watcher\t1\t8000\t10\t/w\tcel inbox watch\nfixture\t2\t400000\t10\t/w\tsh\n'; }
  local trees; trees="$(_steward_mem_trees)"
  assert_contains "$trees" "orphans"
  assert_eq "$(printf '%s\n' "$trees" | awk -F'\t' '$1 == "orphans" { print $2 }')" "398"
  rm -rf "$T"
}

test_steward_failed_roster_cannot_reap_orphan_servers() {
  local t; t="$(mktemp -d)"
  _steward_server_procs() { printf '1 7200 7777 %s/.herdr/worktrees/fixture\n' "$HOME"; }
  kill() { printf '%s\n' "$*" >> "$t/kills"; }
  _steward_orphan_servers '{}' >/dev/null 2>&1
  [ ! -s "$t/kills" ] || { echo 'reaped a server on unknown agent presence'; return 1; }
  rm -rf "$t"
}

# --- a mailbox with no reader must not swallow an escalation -----------------
# Nothing is obliged to read root's mailbox: a root pane or the console may not
# be running. So when root mail sits unread with no live reader, the steward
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
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_root_unread >/dev/null 2>&1; done
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_eq "$(printf '%s\n' "$open" | wc -l)" "1"
  assert_contains "$open" "nobody is reading"
  assert_contains "$open" "widget-orch"
  assert_contains "$open" "blocked"
  rm -rf "$T"
}

test_steward_says_nothing_about_root_mail_when_a_reader_is_alive() {
  _root_unread_fixture
  export STUB_AGENTS='{"result":{"agents":[{"name":"alpha-root"}]}}'
  _STEWARD_WINDOW=0 _steward_root_unread >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  rm -rf "$T"
}

test_steward_clears_the_root_mail_blocker_once_the_mail_is_read() {
  _root_unread_fixture
  _STEWARD_WINDOW=0 _steward_root_unread >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "nobody is reading"
  printf '999' > "$CEL_INBOX_DIR/alpha.root.cursor"
  _STEWARD_WINDOW=0 _steward_root_unread >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared:"
  rm -rf "$T"
}
# A root mailbox that does not parse is not one whose mail was read: the open
# blocker stays, nothing is cleared, and the steward says why in its log.
test_steward_neither_clears_nor_raises_root_mail_it_cannot_parse() {
  _root_unread_fixture
  _STEWARD_WINDOW=0 _steward_root_unread >/dev/null 2>&1
  local before; before="$(cksum < "$CEL_INBOX_DIR/alpha.jsonl")"
  { printf 'not json\n'; cat "$CEL_INBOX_DIR/alpha.jsonl"; } > "$T/torn"; cat "$T/torn" > "$CEL_INBOX_DIR/alpha.jsonl"
  local out; out="$(_STEWARD_WINDOW=0 _steward_root_unread 2>&1)"
  assert_contains "$out" "alpha: root's mailbox $CEL_INBOX_DIR/alpha.jsonl is corrupt - its unread mail is unknown"
  ! grep -q 'cleared:' "$CEL_INBOX_DIR/alpha.jsonl" || { echo "the steward cleared root mail it could not read"; rm -rf "$T"; return 1; }
  tail -n +2 "$CEL_INBOX_DIR/alpha.jsonl" > "$T/good"; cat "$T/good" > "$CEL_INBOX_DIR/alpha.jsonl"
  assert_eq "$(cksum < "$CEL_INBOX_DIR/alpha.jsonl")" "$before"
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "nobody is reading"
  rm -rf "$T"
}

# --- the steward and `up` must agree ---------------------------------------
# The steward and `cel ws up` both resolve a product's orchestrator mode
# through ws_orchestrator_mode, so they reach the same verdict.

test_steward_starts_a_product_the_layout_declares_auto() {
  _orch_fixture
  # The workspace-wide switch, with a product that declares nothing: `up`
  # starts this one, so the steward must reach the same verdict.
  cat > "$T/alpha/workspace.yaml" <<YAML
name: alpha
tickets: {system: linear, trigger_state: Ready}
layout: {orchestrators: auto}
products:
  - {name: bundle, repos: [widget]}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG}
YAML
  _steward_orchestrators "$ROSTER" >/dev/null
  assert_eq "$(cat "$T/launched")" "bundle alpha"
  rm -rf "$T"
}

# A message about failing to start something nobody asked to be started is the
# factory arguing with itself in front of the operator. When the resolved mode
# is manual the steward says that plainly and takes the stale fault down.
test_steward_says_manual_plainly_rather_than_will_not_start() {
  _orch_fixture
  # a stale "will not start" fault for a product that resolves to manual
  _steward_raise alpha "orch-ensure-lone" blocked \
    "steward: alpha/lone declares orchestrator: auto and lone-orch will not start"
  local out; out="$(STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER")"
  assert_contains "$out" "alpha/lone is set to manual; nothing will start it automatically"
  ! printf '%s' "$out" | grep -q 'lone-orch will not start' \
    || { echo "the steward still reports a failure to start a manual product: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c lone "$T/launched" || true)" "0"
  rm -rf "$T"
}

# --- the AFK sweep -----------------------------------------------------------
# The steward notices when the AFK mode authorising it has run out, and raises
# into EVERY registered workspace's mailbox: an expired AFK is a property of
# the box, not of one product. The fixture registry keeps the test off the
# real box's registrations; assertions are on the raises themselves.
_afk_sweep_fixture() { # <until>
  T="$(mktemp -d)"
  export CEL_AFK_STATE="$T/afk"
  export CEL_REGISTRY="$T/registry.yaml"
  mkdir -p "$T/alpha" "$T/beta"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  assert_eq "$(registry_names | sort | paste -sd, -)" "alpha,beta" || return 1
  source "$CEL_ROOT/lib/afk.sh"
  cmd_afk on --until "$1" --reason 'asleep' >/dev/null
  RAISED="$T/raised"; : > "$RAISED"
  _steward_raise() { printf '%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" >> "$RAISED"; }
}
_afk_sweep_teardown() { rm -rf "$T"; unset CEL_AFK_STATE CEL_REGISTRY; }

test_steward_raises_an_expired_afk_still_on() {
  _afk_sweep_fixture '2020-01-01T00:00:00Z' || return 1
  _steward_afk_sweep >/dev/null
  # One raise per registered mailbox, under the condition key that rolls a
  # repeat up onto the item already open rather than posting a fresh one.
  assert_eq "$(wc -l < "$RAISED")" 2 || { cat "$RAISED"; _afk_sweep_teardown; return 1; }
  assert_eq "$(cut -d'|' -f1 "$RAISED" | sort | paste -sd, -)" "alpha,beta"
  assert_eq "$(cut -d'|' -f2 "$RAISED" | sort -u)" "afk-expired"
  assert_contains "$(cat "$RAISED")" "cel afk off"
  assert_contains "$(cat "$RAISED")" "2020-01-01T00:00:00Z"
  _afk_sweep_teardown
}

test_steward_says_nothing_about_a_live_afk() {
  _afk_sweep_fixture '+8h' || return 1
  _steward_afk_sweep >/dev/null
  assert_eq "$(cat "$RAISED")" ""
  _afk_sweep_teardown
}

# AND IT DOES NOT DEPEND ON THIS BOX. With an EMPTY registry the sweep still
# says it out loud in the steward's own output; there is simply no mailbox to
# put it in.
test_steward_afk_sweep_still_speaks_with_an_empty_registry() {
  _afk_sweep_fixture '2020-01-01T00:00:00Z' || return 1
  printf 'workspaces: {}\n' > "$CEL_REGISTRY"
  local out; out="$(_steward_afk_sweep)"
  assert_contains "$out" "AFK expired at 2020-01-01T00:00:00Z"
  assert_eq "$(cat "$RAISED")" ""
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

test_review_sweep_nudges_are_mail_with_zero_prompts_and_stay_rate_limited() {
  _orch_fixture; _nudge_herdr_stub
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s' '[{"number":7,"headRefName":"WG-1-x","headRefOid":"h7","reviewDecision":"APPROVED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","reviews":[{"state":"APPROVED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h7"}}]},
             {"number":8,"headRefName":"WG-2-y","headRefOid":"h8","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","reviews":[{"state":"CHANGES_REQUESTED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h8"}}]},
             {"number":9,"headRefName":"WG-3-z","reviewDecision":"","isDraft":false,"statusCheckRollup":[{"conclusion":"FAILURE"}],"createdAt":"2020-01-01T00:00:00Z"},
             {"number":10,"headRefName":"noticket","reviewDecision":"","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z"}]'
SH
  chmod +x "$T/bin/gh"
  PATH="$T/bin:$PATH" _steward_review_sweep "$LIVE_ROSTER" >/dev/null 2>&1
  assert_eq "$(grep -c '^agent prompt' "$T/herdr.argv" || true)" "0"
  local mail; mail="$(cmd_inbox read --for bundle-orch --workspace alpha --all)"
  assert_contains "$mail" "#7"
  assert_contains "$mail" "#8"
  assert_contains "$mail" "#9"
  assert_contains "$mail" "#10"
  local n; n="$(cmd_inbox count --for bundle-orch --workspace alpha)"
  PATH="$T/bin:$PATH" _steward_review_sweep "$LIVE_ROSTER" >/dev/null 2>&1
  assert_eq "$(cmd_inbox count --for bundle-orch --workspace alpha)" "$n"
  rm -rf "$T"
}

test_stale_and_decision_nudges_to_orchestrators_are_mail_naming_the_reader() {
  _orch_fixture; _nudge_herdr_stub
  local old="2020-01-01T00:00:00Z"
  mkdir -p "$CEL_INBOX_DIR"
  printf '{"id":"1","ts":"%s","from":"w","to":"bundle-orch","kind":"decision","message":"merge or wait?"}\n' "$old" > "$CEL_INBOX_DIR/alpha.jsonl"
  printf '{"id":"2","ts":"%s","from":"w","to":"root","kind":"escalation","message":"stuck"}\n' "$old" >> "$CEL_INBOX_DIR/alpha.jsonl"
  local roster='{"result":{"agents":[{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"},{"name":"alpha-root","pane_id":"w:p1","cwd":"/y"}]}}'
  PATH="$T/bin:$PATH" _steward_mail_sweep "$roster" >/dev/null 2>&1
  assert_eq "$(grep -c '^agent prompt' "$T/herdr.argv" || true)" "0"
  local mail; mail="$(cmd_inbox read --for bundle-orch --workspace alpha --all)"
  assert_contains "$mail" "cel inbox read --for bundle-orch --workspace alpha"
  # an open decision earns no "UNRESOLVED" reminder
  assert_eq "$(printf '%s' "$mail" | grep -c 'UNRESOLVED' || true)" "0"
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cel inbox read --for root --workspace alpha"
  local n; n="$(cmd_inbox read --for bundle-orch --workspace alpha --all | wc -l)"
  PATH="$T/bin:$PATH" _steward_mail_sweep "$roster" >/dev/null 2>&1
  assert_eq "$(cmd_inbox read --for bundle-orch --workspace alpha --all | wc -l)" "$n"
  rm -rf "$T"
}

# ---- one tick, two workspaces, two identities -------------------------------
# alpha acts as acct-b; beta declares nothing and keeps the active account.
# The token set for alpha's sweep must not bleed into beta's.
test_review_sweep_uses_each_workspaces_own_account_without_bleed() {
  _orch_fixture
  printf 'github:\n  user: acct-b\n' >> "$T/alpha/workspace.yaml"
  mkdir -p "$T/beta/repos/gizmo"
  printf 'name: beta\nrepos:\n  - {name: gizmo, url: "git@github.com:other/gizmo.git", prefix: OT}\n' > "$T/beta/workspace.yaml"
  printf '  beta: {path: "%s/beta"}\n' "$T" >> "$CEL_REGISTRY"
  mkdir -p "$T/bin"; export GH_LOG="$T/gh.log"; : > "$GH_LOG"
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s|GH_TOKEN=%s\n' "$*" "${GH_TOKEN-<unset>}" >> "$GH_LOG"
if [ "$1 $2" = "auth token" ]; then [ "$4" = acct-b ] && { echo tok-b; exit 0; }; exit 1; fi
echo '[]'
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/herdr"
  chmod +x "$T/bin/gh" "$T/bin/herdr"
  PATH="$T/bin:$PATH" _steward_review_sweep "$LIVE_ROSTER" >/dev/null
  assert_contains "$(grep -- '--repo someone/widget' "$GH_LOG")" "GH_TOKEN=tok-b"
  assert_contains "$(grep -- '--repo other/gizmo' "$GH_LOG")" "GH_TOKEN=<unset>"
  assert_eq "$(grep -- '--repo other/gizmo' "$GH_LOG" | grep -c tok-b || true)" "0"
  rm -rf "$T"
}

# --- steward reminders never pile up -----------------------------------------
# A reminder is never itself an open item, so later reminders cannot count it
# and one blocker over many ticks leaves nothing open from the steward.
test_cel82_one_blocker_and_many_ticks_leave_one_reminder_counting_one() {
  _orch_fixture; _nudge_herdr_stub
  mkdir -p "$CEL_INBOX_DIR"
  printf '{"id":"1","ts":"2020-01-01T00:00:00Z","from":"w","to":"bundle-orch","kind":"blocked","message":"credit gone"}\n' \
    > "$CEL_INBOX_DIR/alpha.jsonl"
  local i roster='{"result":{"agents":[{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}]}}'
  for i in 1 2 3 4; do
    PATH="$T/bin:$PATH" _STEWARD_WINDOW=0 _steward_mail_sweep "$roster" >/dev/null 2>&1
  done
  # reminders are never filed as open items
  local open; open="$(cmd_inbox open --for bundle-orch --workspace alpha --json | jq -c 'select(.from == "steward")')"
  assert_eq "$open" ""
  # and no "unresolved for Nh" second opinion goes to root
  assert_eq "$(jq -c 'select(.to == "root" and (.message | test("unresolved for")))' "$CEL_INBOX_DIR/alpha.jsonl")" ""
  rm -rf "$T"
}

# Worker done-reports need no action, so they never earn an unread reminder.
test_cel82_status_mail_alone_raises_no_unread_reminder() {
  _orch_fixture; _nudge_herdr_stub
  mkdir -p "$CEL_INBOX_DIR"
  printf '{"id":"1","ts":"2020-01-01T00:00:00Z","from":"w","to":"bundle-orch","kind":"status","message":"done"}\n' \
    > "$CEL_INBOX_DIR/alpha.jsonl"
  local roster='{"result":{"agents":[{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}]}}'
  PATH="$T/bin:$PATH" _STEWARD_WINDOW=0 _steward_mail_sweep "$roster" >/dev/null 2>&1
  assert_eq "$(jq -c 'select(.from == "steward")' "$CEL_INBOX_DIR/alpha.jsonl")" ""
  rm -rf "$T"
}

# A mailbox that does not parse is unknown, not "nothing actionable": the
# sweep says so naming the file, wherever the torn line sits, and concludes
# nothing from it - no reminder, nothing written.
test_steward_mail_sweep_reports_a_corrupt_mailbox_as_unknown_not_empty() {
  _orch_fixture; _nudge_herdr_stub
  mkdir -p "$CEL_INBOX_DIR"
  local f="$CEL_INBOX_DIR/alpha.jsonl" torn out before
  local roster='{"result":{"agents":[{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}]}}'
  local decision='{"id":"1","ts":"2020-01-01T00:00:00Z","from":"w","to":"bundle-orch","kind":"decision","message":"merge or wait?"}'
  for torn in first last; do
    { [ "$torn" = first ] && printf '{"id":"0","ts":\n'
      printf '%s\n' "$decision"
      [ "$torn" = last ] && printf '{"id":"2","ts":\n'; } > "$f"
    before="$(cksum < "$f")"
    out="$(PATH="$T/bin:$PATH" _STEWARD_WINDOW=0 _steward_mail_sweep "$roster" 2>&1)"
    assert_contains "$out" "alpha: mailbox $f is corrupt - its unread mail is unknown" || { echo "torn line $torn"; rm -rf "$T"; return 1; }
    assert_eq "$(cksum < "$f")" "$before" || { echo "torn line $torn: the sweep wrote to a mailbox it could not read"; rm -rf "$T"; return 1; }
    if _steward_unread_actionable alpha bundle-orch >/dev/null 2>&1; then
      echo "torn line $torn: a corrupt mailbox read as nothing actionable"; rm -rf "$T"; return 1
    fi
  done
  rm -rf "$T"
}

test_cel82_credit_alert_clears_once_credit_is_above_the_floor() {
  _rollup_fixture
  _STEWARD_WINDOW=0 _steward_quota >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "deepseek"
  QUOTA_REMAINING="5.00"
  _STEWARD_WINDOW=0 _steward_quota >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  rm -rf "$T"
}

test_cel82_orchestrator_alert_clears_once_it_is_live() {
  _orch_fixture
  mkdir -p "$CEL_INBOX_DIR"
  STUB_LAUNCH_RC=1 _steward_orchestrators "$ROSTER" >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "will not start"
  _steward_orchestrators "$LIVE_ROSTER" >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  rm -rf "$T"
}

# A legacy reminder with no fp is superseded by the first new one, not left
# open beside it.
test_cel82_a_legacy_reminder_without_fp_is_superseded() {
  _orch_fixture
  mkdir -p "$CEL_INBOX_DIR"
  printf '{"id":"5","ts":"2020-01-01T00:00:00Z","from":"steward","to":"bundle-orch","kind":"blocked","message":"steward: you have 3 UNRESOLVED decision(s)/blocker(s)"}\n' \
    > "$CEL_INBOX_DIR/alpha.jsonl"
  _steward_remind alpha bundle-orch remind-open blocked "steward: you have 1 UNRESOLVED decision(s)/blocker(s)"
  local open; open="$(cmd_inbox open --for bundle-orch --workspace alpha --json)"
  assert_eq "$(printf '%s\n' "$open" | grep -c . || true)" "1"
  assert_contains "$open" "you have 1 UNRESOLVED"
  rm -rf "$T"
}

# ...and the old one is resolved BEFORE the new one is written, so an
# interruption between the writes can never leave two live.
test_cel82_old_reminder_is_resolved_before_the_new_one_is_written() {
  _orch_fixture
  mkdir -p "$CEL_INBOX_DIR"
  _steward_remind alpha bundle-orch remind-open blocked "first"
  # fail every write after the first: the resolution must be that write
  # (the steward writes under the mailbox lock, through _inbox_write_line)
  local real; real="$(declare -f _inbox_write_line)"
  _inbox_write_line() { [ -e "$T/wrote" ] && return 1; : > "$T/wrote"; printf '%s\n' "$1" >&9; }
  assert_fails _steward_remind alpha bundle-orch remind-open blocked "second"
  eval "$real"
  assert_eq "$(cmd_inbox open --for bundle-orch --workspace alpha --json | grep -c . || true)" "0"
  rm -rf "$T"
}

# --- an orchestrator brought back without its inbox hook --------------------
# An orchestrator relaunched as a bare `omp --resume` (e.g. by a herdr restart)
# has no hook and cannot receive mail. The steward restarts one that is safe to
# restart, and otherwise says so to root exactly once.
_hook_fixture() { # <status> <composer: empty|draft>
  _orch_fixture
  printf 'bundle-orch\talpha\tbundle\tw:p2\t%s\tstripped\tcel run orchestrator --product bundle --workspace alpha --restart\n' "$1" > "$T/rows"
  STUB_COMPOSER="$2"
  : > "$T/restarted"
  run_stripped_orchestrators() { cat "$T/rows"; }
  _steward_orch_composer_empty() { [ "$STUB_COMPOSER" = empty ]; }
  _steward_restart_orch() { printf '%s %s\n' "$1" "$2" >> "$T/restarted"; }
}
_root_mail() { cmd_inbox read --for root --workspace alpha --all 2>/dev/null; }
_root_open() { cmd_inbox open --for root --workspace alpha --json 2>/dev/null | jq -s 'length'; }

test_steward_restarts_a_stripped_idle_orchestrator_once_and_tells_root() {
  _hook_fixture idle empty
  local out; out="$(_steward_inbox_hooks)"
  assert_eq "$(cat "$T/restarted")" "bundle alpha"
  assert_contains "$out" "bundle-orch"
  assert_contains "$(_root_mail)" "bundle-orch came back without its inbox hook (probably a herdr restart); restarted it with the full launch line"
  rm -rf "$T"
}

test_steward_does_not_restart_a_working_stripped_orchestrator_and_says_so_once() {
  _hook_fixture working empty
  _steward_inbox_hooks >/dev/null
  _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" ""
  assert_eq "$(_root_open)" "1"
  assert_eq "$(_root_mail | grep -c 'cannot receive mail' || true)" "1"
  assert_contains "$(_root_mail)" "cel run orchestrator --product bundle --workspace alpha --restart"
  rm -rf "$T"
}

test_steward_does_not_restart_over_a_draft() {
  _hook_fixture idle draft
  _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" ""
  assert_contains "$(_root_mail)" "cannot receive mail"
  rm -rf "$T"
}

test_steward_escalates_when_the_restart_comes_back_stripped() {
  _hook_fixture idle empty
  _steward_inbox_hooks >/dev/null
  _steward_inbox_hooks >/dev/null   # still stripped on the next tick
  _steward_inbox_hooks >/dev/null
  assert_eq "$(wc -l < "$T/restarted")" "1"
  assert_eq "$(_root_mail | grep -c 'still without its inbox hook' || true)" "1"
  rm -rf "$T"
}

test_steward_leaves_an_orchestrator_with_its_hook_alone() {
  _hook_fixture idle empty
  sed -i 's/\tstripped\t/\tok\t/' "$T/rows"
  local out; out="$(_steward_inbox_hooks)"
  assert_eq "$(cat "$T/restarted")" ""
  assert_eq "$(_root_mail)" ""
  rm -rf "$T"
}
test_steward_unknown_inbox_evidence_replaces_unproven_failure_without_restart() {
  _hook_fixture idle empty
  _steward_raise alpha orch-nohook-bundle blocked 'previous missing-hook claim' >/dev/null
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tunknown\tunused-restart\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" ''
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -sc '[.[].fp]')" '["orch-hook-unverified-bundle"]'
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tok\tunused-restart\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  assert_eq "$(_root_open)" 0
  rm -rf "$T"
}

test_steward_observable_missing_hook_after_unknown_remains_actionable() {
  _hook_fixture idle empty
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tunknown\tunused-restart\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" ''
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tstripped\tunused-restart\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" 'bundle alpha'
  assert_eq "$(_root_open)" 0
  rm -rf "$T"
}

# DEAF: the hook is in argv but its `cel inbox watch --parent` child is gone.
# Same rule as stripped - restart only an idle agent with an empty composer -
# once the deafness has outlasted the hook's own restart backoff.
test_steward_restarts_a_deaf_idle_orchestrator_once_it_stays_deaf() {
  _hook_fixture idle empty
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tdeaf\tcel run orchestrator --product bundle --workspace alpha --restart\t-\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" ""          # first sighting: could be the hook's own restart gap
  assert_eq "$(_root_mail)" ""
  # the next tick, past the confirmation window
  sed -i 's/^\(orch-deaf-seen-alpha-bundle\) .*/\1 1/' "$_STEWARD_STATE"
  local out; out="$(_steward_inbox_hooks)"
  assert_eq "$(cat "$T/restarted")" "bundle alpha"
  assert_contains "$out" "bundle-orch has its inbox hook but no live inbox watcher - restarted it"
  assert_contains "$(_root_mail)" "bundle-orch has its inbox hook but no live inbox watcher (its cel inbox watch --parent child is gone); restarted it so its inbox hook starts a new watcher"
  rm -rf "$T"
}

test_steward_forgets_deafness_that_heals_before_it_is_confirmed() {
  _hook_fixture idle empty
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tdeaf\tunused-restart\t-\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tok\tunused-restart\t-\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  ! grep -q '^orch-deaf-seen-' "$_STEWARD_STATE" || { echo "healed deafness still recorded"; return 1; }
  assert_eq "$(cat "$T/restarted")" ""
  rm -rf "$T"
}

# A row that vanishes (agent gone, roster unreadable) ends the sighting: an
# agent that comes back deaf later is confirmed afresh, not on an old stamp.
test_steward_forgets_deafness_whose_row_vanished() {
  _hook_fixture idle empty
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tdeaf\tunused-restart\t-\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  sed -i 's/^\(orch-deaf-seen-alpha-bundle\) .*/\1 1/' "$_STEWARD_STATE"   # an old sighting
  : > "$T/rows"
  _steward_inbox_hooks >/dev/null
  ! grep -q '^orch-deaf-seen-' "$_STEWARD_STATE" || { echo "vanished row's sighting kept"; return 1; }
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tdeaf\tunused-restart\t-\n' > "$T/rows"
  _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" ""
  rm -rf "$T"
}

test_steward_does_not_restart_a_deaf_orchestrator_over_a_draft() {
  _hook_fixture idle draft
  printf 'bundle-orch\talpha\tbundle\tw:p2\tidle\tdeaf\tcel run orchestrator --product bundle --workspace alpha --restart\t-\n' > "$T/rows"
  CEL_STEWARD_DEAF_CONFIRM=0 _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" ""
  assert_contains "$(_root_mail)" "cannot receive mail - its inbox hook is loaded but its inbox watcher is gone"
  rm -rf "$T"
}

test_steward_restarts_a_deaf_solo_lane_as_a_lane() {
  _hook_fixture idle empty
  _steward_restart_orch() { printf '%s\n' "$*" >> "$T/restarted"; }
  printf 'bundle-disk-cleanup\talpha\tbundle\tw:p3\tidle\tdeaf\tcel run solo --product bundle --lane disk-cleanup --workspace alpha --restart\tdisk-cleanup\n' > "$T/rows"
  CEL_STEWARD_DEAF_CONFIRM=0 _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" "bundle alpha disk-cleanup"
  assert_contains "$(_root_mail)" "bundle-disk-cleanup has its inbox hook but no live inbox watcher"
  rm -rf "$T"
}

test_steward_zero_confirm_deaf_lane_restarts_across_second_rollover() {
  _hook_fixture idle empty
  _steward_restart_orch() { printf '%s\n' "$*" >> "$T/restarted"; }
  printf 'bundle-disk-cleanup\talpha\tbundle\tw:p3\tidle\tdeaf\tcel run solo --product bundle --lane disk-cleanup --workspace alpha --restart\tdisk-cleanup\n' > "$T/rows"
  printf '1700000000\n' > "$T/clock"
  date() {
    if [ "${1:-}" = +%s ]; then
      local clock
      read -r clock < "$T/clock"
      printf '%s\n' "$((clock + 1))" > "$T/clock"
      printf '%s\n' "$clock"
    else
      command date "$@"
    fi
  }
  CEL_STEWARD_DEAF_CONFIRM=0 _steward_inbox_hooks >/dev/null
  assert_eq "$(cat "$T/restarted")" 'bundle alpha disk-cleanup'
  assert_contains "$(_root_mail)" 'bundle-disk-cleanup has its inbox hook but no live inbox watcher'
  rm -rf "$T"
}


# The composer is empty only when the pane PROVES it: an editor box between
# two dividers with nothing in it. Anything else - text, no box, no read - is
# a draft the steward must not kill.
test_steward_composer_is_empty_only_when_provably_so() {
  local frame=$'● done\n────────────\n\n────────────\n~/alpha  ctx 12%'
  _steward_composer_empty_text "$frame"
  assert_fails _steward_composer_empty_text $'● done\n────────────\nhalf a thought\n────────────\nfooter'
  assert_fails _steward_composer_empty_text $'● done\nno editor box here'
  assert_fails _steward_composer_empty_text ""
}

# --- one summary line per workspace per day, never a decision ----------------
test_cel93_steward_summarises_owner_decisions_once_a_day() {
  _orch_fixture; _nudge_herdr_stub
  source "$CEL_ROOT/lib/decide.sh"
  CEL_INBOX_ME=bundle-orch cmd_decide ask --workspace alpha --title "pick a style" --context "The widget build broke after the alpha merge and the beta release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, beta slips." >/dev/null 2>&1
  printf '{"id":"1","ts":"2020-01-01T00:00:00Z","from":"w","to":"bundle-orch","kind":"blocked","message":"credit gone"}\n' \
    >> "$CEL_INBOX_DIR/alpha.jsonl"
  local i roster='{"result":{"agents":[{"name":"bundle-orch","pane_id":"w:p2","cwd":"/x"}]}}'
  for i in 1 2 3; do
    PATH="$T/bin:$PATH" _STEWARD_WINDOW=0 _steward_mail_sweep "$roster" >/dev/null 2>&1
  done
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  assert_eq "$(jq -c 'select(.from == "steward" and (.message | test("owner decision")))' "$f" | grep -c . || true)" "1"
  assert_eq "$(jq -c 'select(.from == "steward" and .kind != "status" and .kind != "resolution")' "$f")" ""
  assert_eq "$(jq -c 'select(.message | test("UNRESOLVED"))' "$f")" ""
  # nothing routed (no people:): the line reads as it always has
  assert_eq "$(jq -r 'select(.from == "steward") | .message' "$f" | grep -c 'waiting on' || true)" "0"
  rm -rf "$T"
}

# The daily line says who the routed questions wait on, per person; with no
# routed question it reads exactly as before.
test_steward_summary_counts_open_decisions_per_person() {
  _orch_fixture; _nudge_herdr_stub
  source "$CEL_ROOT/lib/decide.sh"
  local f="$CEL_INBOX_DIR/alpha.jsonl" i
  for i in 1 2 3 4; do
    jq -nc --arg id "17911000000000000$i" --arg n "$i" '{id: $id, ts: "2020-01-01T00:00:00Z", to: "owner", from: "atlas-orch",
      kind: "decision", title: ("q" + $n), asker: "atlas-orch"}
      + (if $n == "1" or $n == "2" then {route: {role: "qa", product: "atlas", people: ["jo"]}}
         elif $n == "3" then {route: {role: "owner", product: null, people: ["sam", "jo"]}} else {} end)' >> "$f"
  done
  PATH="$T/bin:$PATH" _STEWARD_WINDOW=0 _steward_mail_sweep '{"result":{"agents":[]}}' >/dev/null 2>&1
  assert_contains "$(jq -r 'select(.from == "steward" and (.message | test("owner decision"))) | .message' "$f")" \
    "steward: 4 open owner decision(s) in alpha, oldest" || { rm -rf "$T"; return 1; }
  assert_contains "$(jq -r 'select(.from == "steward" and (.message | test("owner decision"))) | .message' "$f")" \
    "waiting on jo 3, sam 1; 1 unrouted" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- the steward stays quiet about things that need no action ---------------
# Each case below is a nudge that needs no action and must not be sent.
_cel96_sweep() { # <gh-json>
  _orch_fixture; _nudge_herdr_stub
  printf '%s' "$1" > "$T/prs.json"
  cat > "$T/bin/gh" <<SH
#!/usr/bin/env bash
cat "$T/prs.json"
SH
  chmod +x "$T/bin/gh"
  PATH="$T/bin:$PATH" _steward_review_sweep "$LIVE_ROSTER" >/dev/null 2>&1
  CEL96_MAIL="$(cmd_inbox read --for bundle-orch --workspace alpha --all)"
}

test_cel96_a_superseded_or_held_pr_is_never_nudged() {
  _cel96_sweep '[{"number":41,"headRefName":"WG-1-x","headRefOid":"h1","reviewDecision":"APPROVED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","labels":[{"name":"superseded"}],"reviews":[{"state":"APPROVED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h1"}}]},
                 {"number":42,"headRefName":"WG-2-y","headRefOid":"h2","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[{"conclusion":"FAILURE"}],"createdAt":"2020-01-01T00:00:00Z","labels":[{"name":"Hold"}],"reviews":[{"state":"CHANGES_REQUESTED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h2"}}]},
                 {"number":43,"headRefName":"WG-3-z","headRefOid":"h3","reviewDecision":"APPROVED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","labels":[],"reviews":[{"state":"APPROVED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h3"}}]}]'
  assert_eq "$(printf '%s' "$CEL96_MAIL" | grep -c '#41' || true)" "0"
  assert_eq "$(printf '%s' "$CEL96_MAIL" | grep -c '#42' || true)" "0"
  assert_contains "$CEL96_MAIL" "PR #43 on widget is APPROVED"
  rm -rf "$T"
}

test_cel96_an_approval_of_an_old_head_is_not_approved() {
  _cel96_sweep '[{"number":41,"headRefName":"WG-1-x","headRefOid":"new","reviewDecision":"APPROVED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","labels":[],"reviews":[{"state":"APPROVED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"old"}}]}]'
  assert_eq "$(printf '%s' "$CEL96_MAIL" | grep -c 'APPROVED' || true)" "0"
  rm -rf "$T"
}

test_cel96_changes_requested_on_a_superseded_head_is_not_nagged() {
  # ana asked for changes on `old`; ben pushed `new`. The fix is on the branch.
  _cel96_sweep '[{"number":41,"headRefName":"WG-1-x","headRefOid":"new","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","labels":[],"reviews":[{"state":"CHANGES_REQUESTED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"old"}}]},
                 {"number":42,"headRefName":"WG-2-y","headRefOid":"h2","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","labels":[],"reviews":[{"state":"CHANGES_REQUESTED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h2"}},{"state":"APPROVED","submittedAt":"2020-01-03T00:00:00Z","commit":{"oid":"h2"}}]}]'
  assert_eq "$(printf '%s' "$CEL96_MAIL" | grep -c 'changes requested' || true)" "0"
  rm -rf "$T"
}

test_cel96_changes_requested_on_the_current_head_is_still_nagged() {
  _cel96_sweep '[{"number":41,"headRefName":"WG-1-x","headRefOid":"h1","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","labels":[],"reviews":[{"state":"APPROVED","submittedAt":"2020-01-01T00:00:00Z","commit":{"oid":"h0"}},{"state":"CHANGES_REQUESTED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h1"}}]}]'
  assert_contains "$CEL96_MAIL" "PR #41 on widget has changes requested"
  rm -rf "$T"
  # an approval submitted later, but of an OLD head, answers nothing
  _cel96_sweep '[{"number":42,"headRefName":"WG-2-y","headRefOid":"h2","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[],"createdAt":"2020-01-01T00:00:00Z","labels":[],"reviews":[{"state":"CHANGES_REQUESTED","submittedAt":"2020-01-02T00:00:00Z","commit":{"oid":"h2"}},{"state":"APPROVED","submittedAt":"2020-01-03T00:00:00Z","commit":{"oid":"h1"}}]}]'
  assert_contains "$CEL96_MAIL" "PR #42 on widget has changes requested"
  rm -rf "$T"
}

# Ticket nags are for the fleet's own open work: not ben's ticket, not a Done
# ticket, not one the owner has marked blocked.
test_cel96_ticket_nags_skip_others_done_and_blocked_tickets() {
  _orch_fixture
  printf 'LINEAR_API_KEY=fixture-alpha\n' > "$T/alpha/env.local"
  : > "$T/sent"
  curl() {
    printf '%s' '{"data":{"issues":{"nodes":[
      {"identifier":"WG-1","title":"mine","assignee":{"isMe":true},"state":{"name":"Ready","type":"unstarted"},"labels":{"nodes":[]}},
      {"identifier":"WG-2","title":"bens","assignee":{"isMe":false},"state":{"name":"Ready","type":"unstarted"},"labels":{"nodes":[]}},
      {"identifier":"WG-3","title":"done","assignee":{"isMe":true},"state":{"name":"Done","type":"completed"},"labels":{"nodes":[]}},
      {"identifier":"WG-4","title":"cancelled","assignee":null,"state":{"name":"Cancelled","type":"canceled"},"labels":{"nodes":[]}},
      {"identifier":"WG-5","title":"held","assignee":{"isMe":true},"state":{"name":"Ready","type":"unstarted"},"labels":{"nodes":[{"name":"Blocked"}]}},
      {"identifier":"WG-6","title":"stated","assignee":{"isMe":true},"state":{"name":"Blocked","type":"started"},"labels":{"nodes":[]}}]}}}'
  }
  local sent=""
  cmd_inbox() { printf '%s\n' "$3" >> "$T/sent"; }
  _steward_ready_tickets "$LIVE_ROSTER" >/dev/null
  sent="$(cat "$T/sent")"
  assert_contains "$sent" "WG-1 "
  local id; for id in WG-2 WG-3 WG-4 WG-5 WG-6; do
    assert_eq "$(printf '%s' "$sent" | grep -c "$id " || true)" "0"
  done
  rm -rf "$T"
}

# An expired AFK is one item counting its raises, resolved once AFK is off.
test_cel96_afk_expired_is_one_item_counting_raises_and_resolves_when_cleared() {
  _afk_sweep_fixture '2020-01-01T00:00:00Z' || return 1
  # the fixture records raises; this test wants the real mailbox behind them
  _steward_raise() { cmd_inbox send root "$4" --from steward --workspace "$1" --kind "$3" --fp "$2" >/dev/null 2>&1 || true; }
  export CEL_INBOX_DIR="$T/inbox"; mkdir -p "$CEL_INBOX_DIR"
  local i; for i in $(seq 1 100); do _steward_afk_sweep >/dev/null 2>&1; done
  local f="$CEL_INBOX_DIR/alpha.jsonl" id
  # one item, 99 updates on it: a count of 100 on one unresolved condition
  assert_eq "$(jq -s '[.[] | select(.fp == "afk-expired" and .kind == "status")] | length' "$f")" "1"
  id="$(_inbox_open_fp alpha afk-expired steward root)"
  assert_eq "$(jq -s --arg i "$id" '1 + ([.[] | select(.kind == "update" and .ref == $i)] | length)' "$f")" "100"
  cmd_afk off >/dev/null 2>&1
  _steward_afk_sweep >/dev/null 2>&1
  assert_eq "$(_inbox_open_fp alpha afk-expired steward root)" ""
  assert_eq "$(_inbox_open_fp beta afk-expired steward root)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "resolution" and .ref == $i)] | length' "$f")" "1"
  _afk_sweep_teardown; unset CEL_INBOX_DIR
}

# --- the orchestrators' own pool, warned before it is spent ------------------
# The orchestrators run on omp's Anthropic credentials, not the gateway, so a
# spent pool stops their turns with no word anywhere. The steward reads `omp
# usage --json` (no model call) and says so ONCE, to root, while there is still
# headroom to act on.
_pool_fixture() { # <jq-filter applied to the omp fixture>
  source "$CEL_ROOT/lib/quota.sh"
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  POOL_FILTER="$1"
  _sub_omp_usage() { jq "$POOL_FILTER" "$CEL_ROOT/tests/fixtures/omp-usage.json"; }
}
# every anthropic credential at or above 85% on its unscoped 5h or 7d window
_POOL_HOT='(.reports[] | select(.provider == "anthropic") | .limits[]
            | select(.id == "anthropic:7d") | .amount.usedFraction) |= 0.9'
_POOL_DEAD='.disabledCredentials = [{id: 10, provider: "anthropic", cause: "oauth refresh failed",
            email: "ana@alpha.test", accountId: "ant-ana"}]'

test_steward_raises_one_item_when_the_orchestrator_pool_is_nearly_spent() {
  _pool_fixture "$_POOL_HOT"
  local i
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_orch_pool >/dev/null 2>&1; done
  local open; open="$(cmd_inbox open --for root --workspace alpha --json | jq -s '.')"
  assert_eq "$(printf '%s' "$open" | jq 'length')" 1
  assert_contains "$(printf '%s' "$open" | jq -r '.[0].fp // .[0].fingerprint // ""')" "orch-pool"
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "orchestrator"
  rm -rf "$T"
}

test_steward_raises_the_pool_item_for_a_disabled_credential() {
  _pool_fixture "$_POOL_DEAD"
  _steward_orch_pool >/dev/null 2>&1
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_contains "$open" "ana@alpha.test"
  assert_contains "$open" "omp login anthropic"
  rm -rf "$T"
}

test_steward_resolves_the_pool_item_when_headroom_returns() {
  _pool_fixture "$_POOL_HOT"
  _steward_orch_pool >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "orchestrator"
  POOL_FILTER='.'
  _steward_orch_pool >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  rm -rf "$T"
}

# The fixture as recorded has one account at 100% and two with headroom:
# that is a working pool, and the steward says nothing about it.
test_steward_is_silent_about_a_pool_with_headroom() {
  _pool_fixture '.'
  _steward_orch_pool >/dev/null 2>&1
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" ""
  rm -rf "$T"
}

# An unreadable omp answer is no evidence: it must not clear a true warning.
test_steward_keeps_the_pool_item_when_omp_answers_garbage() {
  _pool_fixture "$_POOL_HOT"
  _steward_orch_pool >/dev/null 2>&1
  _sub_omp_usage() { printf 'not json'; }
  _steward_orch_pool >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "orchestrator"
  rm -rf "$T"
}

# OWNER-ONLY, SO ONCE PER CHANGE. A credential omp disabled comes back only
# through an interactive `omp login anthropic`; no tick changes it. It is said
# when it starts, again only when the set of disabled credentials changes, and
# taken down when it is empty.
test_steward_raises_a_disabled_credential_once_per_change_of_state() {
  _pool_fixture "$_POOL_DEAD"
  local f="$CEL_INBOX_DIR/alpha.jsonl" i
  for i in 1 2 3 4 5; do _STEWARD_WINDOW=0 _steward_orch_pool >/dev/null 2>&1; done
  assert_eq "$(jq -s '[.[] | select(.from == "steward" and (.message | contains("ana@alpha.test")))] | length' "$f")" "1"
  # a second credential goes: that is a change, said once
  POOL_FILTER="$_POOL_DEAD"' | .disabledCredentials += [{provider: "anthropic", email: "ben@alpha.test", accountId: "ant-ben"}]'
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_orch_pool >/dev/null 2>&1; done
  assert_eq "$(jq -s '[.[] | select(.from == "steward" and (.message | contains("ben@alpha.test")))] | length' "$f")" "1"
  assert_eq "$(jq -s '[.[] | select(.from == "steward" and .kind != "resolution")] | length' "$f")" "2"
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "omp login anthropic"
  # the owner logs back in: the item comes down
  POOL_FILTER='.'
  _steward_orch_pool >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" ""
  rm -rf "$T"
}

# --- a blocked rex upgrade is said once per version -------------------------
# The block's reason names the reviewers and sessions in the way, and that list
# changes with every PR review that starts or ends. Root hears a version once
# when it is first blocked and once more after a day of it - never because the
# list moved. The round itself is lib/rex.sh's (tests/rex-generation.test.sh);
# here it is a fixture.
_rexup_fixture() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  CEL_STEWARD_STATE="$T/state"; _STEWARD_STATE="$T/state"
  REXUP_ROUND=""; REXUP_POLICY=""
  rex_upgrade_round() { [ -z "$REXUP_ROUND" ] || printf '%s\n' "$REXUP_ROUND"; }
  _rex_policy_versions() { [ -z "$REXUP_POLICY" ] || printf '%s\n' "$REXUP_POLICY"; }
}
_rexup_blocked() { # <version> <who is in the way>
  REXUP_ROUND="$(printf 'blocked\t%s\tthese Rex agents could not be resumed after a server restart: %s' "$1" "$2")"
  _steward_rex_upgrade >/dev/null 2>&1
}
# Every word root got about a blocked rex: items and their updates.
_rexup_alerts() {
  jq -s '[.[] | select(.from == "steward" and .to == "root" and (.kind == "blocked" or .kind == "update")
          and (.message | startswith("steward: rex")))] | length' "$CEL_INBOX_DIR/alpha.jsonl"
}
_rexup_open() { cmd_inbox open --for root --workspace alpha 2>/dev/null; }

test_steward_says_a_blocked_rex_upgrade_once_however_the_reviewers_churn() {
  _rexup_fixture
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer; widget-pr-8-review: a reviewer'
  _rexup_blocked 0.0.2-gbbb 'widget-pr-8-review: a reviewer'
  _rexup_blocked 0.0.2-gbbb 'gizmo-pr-3-review: a reviewer'
  assert_eq "$(_rexup_alerts)" 1
  # the list still goes with the one word that is said
  assert_contains "$(_rexup_open)" "rex 0.0.2-gbbb is available"
  assert_contains "$(_rexup_open)" "widget-pr-7-review"
  rm -rf "$T"
}

test_steward_says_a_new_blocked_rex_version_again() {
  _rexup_fixture
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
  _rexup_blocked 0.0.3-gccc 'widget-pr-7-review: a reviewer'
  _rexup_blocked 0.0.3-gccc 'widget-pr-9-review: a reviewer'
  assert_eq "$(_rexup_alerts)" 2
  # one open item, about the new version: the old version's is taken down
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -s 'length')" 1
  assert_contains "$(_rexup_open)" "rex 0.0.3-gccc is available"
  rm -rf "$T"
}

# A mailbox from before roll-up can hold more than one open blocked item: a
# new version takes every one of them down, so its word opens a fresh item
# instead of landing as an update on an older version's.
test_steward_new_blocked_rex_version_replaces_every_open_item() {
  _rexup_fixture
  local id
  for id in 1690000000000000001 1690000000000000002; do
    printf '{"id":"%s","ts":"2026-10-01T00:00:00+00:00","to":"root","from":"steward","kind":"blocked","message":"steward: rex 0.0.1-gaaa is available, but the managed upgrade will not restart the Rex server: old","fp":"rex-upgrade-blocked"}\n' \
      "$id" >> "$CEL_INBOX_DIR/alpha.jsonl"
  done
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -s 'length')" 1
  id="$(_inbox_open_fp alpha rex-upgrade-blocked steward root)"
  assert_contains "$(jq -rs --arg i "$id" '.[] | select(.id == $i) | .message' "$CEL_INBOX_DIR/alpha.jsonl")" \
    "rex 0.0.2-gbbb is available"
  rm -rf "$T"
}

test_steward_says_a_rex_upgrade_blocked_for_a_day_once_more() {
  _rexup_fixture
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
  # the block began a day and a bit ago
  printf 'rex-upgrade-blocked 0.0.2-gbbb %s 0\n' "$(( $(date +%s) - 90000 ))" > "$T/state"
  _rexup_blocked 0.0.2-gbbb 'widget-pr-8-review: a reviewer'
  _rexup_blocked 0.0.2-gbbb 'widget-pr-9-review: a reviewer'
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
  assert_eq "$(_rexup_alerts)" 2
  assert_eq "$(jq -s '[.[] | select(.from == "steward" and (.message | contains("blocked for over a day")))] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 1
  # the day-old word is an update on the same item, with the list as it is now
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -s 'length')" 1
  assert_contains "$(jq -rs '[.[] | select(.kind == "update")] | last | .message' "$CEL_INBOX_DIR/alpha.jsonl")" "widget-pr-8-review"
  rm -rf "$T"
}

# The item comes down when the block clears or the version is installed. A
# block that clears and comes back for the same version is not news; a skip
# whose answer about the block is unknown, or apt that cannot say what is
# installed, takes nothing down.
test_steward_resolves_the_blocked_rex_item_when_the_block_clears_or_rex_is_installed() {
  _rexup_fixture
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
  REXUP_ROUND="$(printf 'waiting\t0.0.2-gbbb\tanother Rex server change is in progress\tprecheck')"
  _steward_rex_upgrade >/dev/null 2>&1
  assert_contains "$(_rexup_open)" "rex 0.0.2-gbbb"
  REXUP_ROUND="$(printf 'waiting\t0.0.2-gbbb\tnot every Rex agent went idle within 120s: alpha-orch (working)\tbusy')"
  _steward_rex_upgrade >/dev/null 2>&1
  assert_eq "$(_rexup_open)" ""
  _rexup_blocked 0.0.2-gbbb 'widget-pr-8-review: a reviewer'
  assert_eq "$(_rexup_alerts)" 1
  assert_eq "$(_rexup_open)" ""
  # back blocked under a new version, then installed by hand
  _rexup_blocked 0.0.3-gccc 'widget-pr-8-review: a reviewer'
  assert_contains "$(_rexup_open)" "rex 0.0.3-gccc"
  REXUP_ROUND=""
  _steward_rex_upgrade >/dev/null 2>&1
  assert_contains "$(_rexup_open)" "rex 0.0.3-gccc"
  REXUP_POLICY="$(printf '0.0.2-gbbb\t0.0.3-gccc\t1')"
  _steward_rex_upgrade >/dev/null 2>&1
  assert_contains "$(_rexup_open)" "rex 0.0.3-gccc"
  REXUP_POLICY="$(printf '0.0.3-gccc\t0.0.3-gccc\t1')"
  _steward_rex_upgrade >/dev/null 2>&1
  assert_eq "$(_rexup_open)" ""
  assert_eq "$(grep -c '^rex-upgrade-blocked ' "$T/state" || true)" 0
  rm -rf "$T"
}

# The steward decides on the round's reason code, never its wording: a skip
# that got past every blocking check clears the item, one that did not keeps
# it, and a code it does not know - or none - keeps it too.
test_steward_maps_each_rex_waiting_code_to_clear_or_keep() {
  local code want
  for code in busy:clear admission:clear record:clear precheck:keep rechecked:keep bogus:keep :keep; do
    want="${code#*:}"; code="${code%%:*}"
    _rexup_fixture
    _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
    # the same words every time: only the code decides
    if [ -n "$code" ]; then
      REXUP_ROUND="$(printf 'waiting\t0.0.2-gbbb\tnot every Rex agent went idle within 120s: x\t%s' "$code")"
    else
      REXUP_ROUND="$(printf 'waiting\t0.0.2-gbbb\tnot every Rex agent went idle within 120s: x')"
    fi
    _steward_rex_upgrade >/dev/null 2>&1
    if [ "$want" = clear ]; then
      assert_eq "$(_rexup_open)" "" || { echo "code '$code' kept the item"; rm -rf "$T"; return 1; }
    else
      assert_contains "$(_rexup_open)" "rex 0.0.2-gbbb" || { echo "code '$code' cleared the item"; rm -rf "$T"; return 1; }
    fi
    rm -rf "$T"
  done
}

# An alert that was not delivered is not recorded as said: the next round
# says it.
test_steward_does_not_record_a_blocked_rex_alert_that_failed_to_send() {
  _rexup_fixture
  local real; real="$(declare -f cmd_inbox)"
  cmd_inbox() { [ "$1" != send ] || return 1; }
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
  eval "$real"
  assert_eq "$(cat "$T/state" 2>/dev/null | grep -c '^rex-upgrade-blocked ' || true)" 0 || { rm -rf "$T"; return 1; }
  _rexup_blocked 0.0.2-gbbb 'widget-pr-7-review: a reviewer'
  assert_eq "$(_rexup_alerts)" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^rex-upgrade-blocked 0.0.2-gbbb .* 0$' "$T/state")" 1 || { rm -rf "$T"; return 1; }
  # the day-old reminder too: a failed send leaves stage 0 for the next round
  printf 'rex-upgrade-blocked 0.0.2-gbbb %s 0\n' "$(( $(date +%s) - 90000 ))" > "$T/state"
  cmd_inbox() { [ "$1" != send ] || return 1; }
  _rexup_blocked 0.0.2-gbbb 'widget-pr-8-review: a reviewer'
  eval "$real"
  assert_eq "$(grep -c '^rex-upgrade-blocked 0.0.2-gbbb .* 0$' "$T/state")" 1 || { rm -rf "$T"; return 1; }
  _rexup_blocked 0.0.2-gbbb 'widget-pr-8-review: a reviewer'
  assert_eq "$(_rexup_alerts)" 2 || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^rex-upgrade-blocked 0.0.2-gbbb .* 1$' "$T/state")" 1 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- stale decisions get one nudge per asker per day -------------------------
test_cel101_steward_asks_each_asker_about_stale_decisions_once_a_day() {
  _orch_fixture; _nudge_herdr_stub
  source "$CEL_ROOT/lib/decide.sh"
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"old one","asker":"bundle-orch","options":[]}' \
    '{"id":"1000000002","ts":"2020-01-02T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"old two","asker":"bundle-orch","options":[]}' \
    '{"id":"1000000003","ts":"2020-01-02T00:00:00Z","from":"gadget-orch","to":"owner","kind":"decision","title":"old three","asker":"gadget-orch","options":[]}' >> "$f"
  CEL_INBOX_ME=bundle-orch cmd_decide ask --workspace alpha --title "fresh one" --context "The widget build broke after the alpha merge and the beta release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, beta slips." >/dev/null 2>&1
  local i roster='{"result":{"agents":[]}}'
  for i in 1 2 3; do
    PATH="$T/bin:$PATH" _STEWARD_WINDOW=0 _steward_mail_sweep "$roster" >/dev/null 2>&1
  done
  local b; b="$(jq -c 'select(.from == "steward" and .to == "bundle-orch" and (.message | test("withdraw")))' "$f")"
  assert_eq "$(printf '%s\n' "$b" | grep -c . || true)" "1"
  assert_contains "$b" "old one"
  assert_contains "$b" "old two"
  assert_contains "$b" "cel decide withdraw"
  if printf '%s' "$b" | grep -q 'fresh one'; then echo "nudged about a fresh decision"; return 1; fi
  assert_eq "$(jq -c 'select(.from == "steward" and .to == "gadget-orch" and (.message | test("withdraw")))' "$f" | grep -c . || true)" "1"
  rm -rf "$T"
}

# A re-asked question is not stale; concurrent sweeps send once.
test_cel101_stale_nudge_counts_from_the_last_reask_and_sends_once_concurrently() {
  _orch_fixture; _nudge_herdr_stub
  source "$CEL_ROOT/lib/decide.sh"
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"reasked","asker":"bundle-orch","options":[]}' \
    '{"id":"1000000002","ts":"2020-01-01T00:00:00Z","from":"gadget-orch","to":"owner","kind":"decision","title":"left alone","asker":"gadget-orch","options":[]}' >> "$f"
  CEL_INBOX_ME=bundle-orch cmd_decide ask --workspace alpha --title "reasked" --context "The widget build broke after the alpha merge and the beta release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, beta slips." >/dev/null 2>&1
  local i pids=""; for i in 1 2 3 4; do
    ( PATH="$T/bin:$PATH" _steward_decide_stale_sweep >/dev/null 2>&1 ) & pids="$pids $!"
  done
  # shellcheck disable=SC2086
  wait $pids
  assert_eq "$(jq -c 'select(.from == "steward" and .to == "bundle-orch")' "$f")" ""
  assert_eq "$(jq -c 'select(.from == "steward" and .to == "gadget-orch")' "$f" | grep -c . || true)" "1"
  rm -rf "$T"
}

# --- "still needed" is remembered for a week unless it changes --------------
_cel128_sweep_msgs() { # <f> -> count of stale nudges to bundle-orch
  jq -c 'select(.from == "steward" and .to == "bundle-orch")' "$1" | grep -c . || true
}
test_cel128_confirmed_decision_is_skipped_until_a_week_passes_or_it_changes() {
  _orch_fixture; _nudge_herdr_stub
  source "$CEL_ROOT/lib/decide.sh"
  local f="$CEL_INBOX_DIR/alpha.jsonl" now; now="$(date -Is)"
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"confirmed","asker":"bundle-orch","options":[]}' \
    '{"id":"1000000002","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"unconfirmed","asker":"bundle-orch","options":[]}' >> "$f"
  CEL_INBOX_ME=bundle-orch cmd_decide confirm 1000000001 --why "still blocks the release" >/dev/null 2>&1
  assert_eq "$(jq -c 'select(.kind == "confirm" and .ref == "1000000001")' "$f" | grep -c .)" "1"
  local st="$_STEWARD_STATE"
  # unconfirmed is listed; confirmed is not
  PATH="$T/bin:$PATH" _steward_decide_stale_sweep >/dev/null 2>&1
  local m; m="$(jq -r 'select(.from == "steward" and .to == "bundle-orch") | .message' "$f")"
  assert_contains "$m" "unconfirmed"
  assert_contains "$m" "cel decide confirm"
  if printf '%s' "$m" | grep -q '\[1000000001\]'; then echo "confirmed decision re-listed"; return 1; fi
  # unconfirmed still listed the next day; confirmed alone stays quiet
  : > "$st"
  PATH="$T/bin:$PATH" _steward_decide_stale_sweep >/dev/null 2>&1
  assert_eq "$(_cel128_sweep_msgs "$f")" "2"
  CEL_INBOX_ME=bundle-orch cmd_decide withdraw 1000000002 --why done >/dev/null 2>&1
  : > "$st"
  PATH="$T/bin:$PATH" _steward_decide_stale_sweep >/dev/null 2>&1
  assert_eq "$(_cel128_sweep_msgs "$f")" "2"
  # after the week it is listed again
  : > "$st"
  CEL_DECIDE_CONFIRM_SECS=0 PATH="$T/bin:$PATH" _steward_decide_stale_sweep >/dev/null 2>&1
  assert_eq "$(_cel128_sweep_msgs "$f")" "3"
  rm -rf "$T"
}
test_cel128_a_change_after_the_confirm_relists_it_at_once() {
  _orch_fixture; _nudge_herdr_stub
  source "$CEL_ROOT/lib/decide.sh"
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  printf '%s\n' \
    '{"id":"1000000001","ts":"2020-01-01T00:00:00Z","from":"bundle-orch","to":"owner","kind":"decision","title":"edited","asker":"bundle-orch","options":[]}' \
    '{"id":"c1","ts":"2020-01-02T00:00:00Z","kind":"confirm","ref":"1000000001","by":"bundle-orch","to":"owner"}' \
    '{"id":"u1","ts":"2020-01-03T00:00:00Z","kind":"update","ref":"1000000001","from":"bundle-orch","to":"owner","title":"edited","context":"new"}' >> "$f"
  # the confirm is days old but the edit came after it: listed now (week not over)
  CEL_DECIDE_CONFIRM_SECS=999999999 PATH="$T/bin:$PATH" _steward_decide_stale_sweep >/dev/null 2>&1
  assert_eq "$(_cel128_sweep_msgs "$f")" "1"
  rm -rf "$T"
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
  local i; for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_usage_pace >/dev/null 2>&1; done
  # a warning, not a blocker: one status item, the repeats roll up onto it
  local f="$CEL_INBOX_DIR/alpha.jsonl" id
  assert_eq "$(jq -s '[.[] | select(.fp == "usage-pace")] | length' "$f")" "1"
  id="$(_inbox_open_fp alpha usage-pace steward root)"
  [ -n "$id" ] || { echo "no open usage-pace item"; return 1; }
  assert_contains "$(jq -r 'select(.fp == "usage-pace") | .message' "$f")" "ana@alpha.test"
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i)] | length' "$f")" "2"
  # off pace again: the steward takes its own item down
  _pace_set 20 172800
  _steward_usage_pace >/dev/null 2>&1
  assert_eq "$(_inbox_open_fp alpha usage-pace steward root)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "resolution" and .ref == $i)] | length' "$f")" "1"
  rm -rf "$T"
}

test_steward_says_nothing_about_usage_with_headroom() {
  _pace_fixture 20 172800
  _steward_usage_pace >/dev/null 2>&1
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
  _STEWARD_WINDOW=0 _steward_usage_pace >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl" id past i
  id="$(_inbox_open_fp alpha usage-pace steward root)"
  [ -n "$id" ] || { echo "no open usage-pace item"; return 1; }
  # the reset goes by; the cached reading still says 97%
  _pace_set 97 -3600
  past="$(jq -r '.[0].windows[0].resets_at' "$T/subs.json")"
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_usage_pace >/dev/null 2>&1; done
  assert_eq "$(_inbox_open_fp alpha usage-pace steward root)" ""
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
  _steward_usage_pace >/dev/null 2>&1
  id="$(_inbox_open_fp alpha usage-pace steward root)"
  [ -n "$id" ] || { echo "97% of $1 raised no usage-pace item"; return 1; }
  # the reset passes and nothing re-reads the account - the incident: the
  # gateway's reading sat in the cache four hours past its reset
  _reset_passes
  past="$(jq -r '.windows[0].resets_at' "$(_sub_cache_file claude pi)")"
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_usage_pace >/dev/null 2>&1; done
  assert_eq "$(_inbox_open_fp alpha usage-pace steward root)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i)] | length' "$f")" "0"
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "resolution" and .ref == $i)] | length' "$f")" "1"
  # the raise quoted it while it was ahead; nothing said since does
  assert_eq "$(jq -s --arg i "$id" --arg p "$past" '[.[] | select(.id != $i) | (.message // "") | select(contains($p))] | length' "$f")" "0"
  assert_eq "$(_sub_line "$(subscription_list --cached | jq -c '.[0]')")" "$1 reset, no fresh reading   "
  # then the account's own read fails: still down, still said once
  for i in 1 2 3; do
    _STEWARD_WINDOW=0 _steward_subscriptions >/dev/null 2>&1
    _STEWARD_WINDOW=0 _steward_usage_pace >/dev/null 2>&1
  done
  assert_eq "$(_inbox_open_fp alpha usage-pace steward root)" ""
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("cleared:"))] | length' "$f")" "1"
  assert_eq "$(_sub_line "$(subscription_list --cached | jq -c '.[0]')")" "$1 reset, no fresh reading   unreadable: the usage endpoint could not be read - not signed in here, or it is down"
  # the new window, read fresh and over the line: raised again, at once
  _reset_reading "$1" 97 600
  _steward_usage_pace >/dev/null 2>&1
  [ -n "$(_inbox_open_fp alpha usage-pace steward root)" ] || {
    echo "a fresh post-reset reading at 97% of $1 raised nothing"; return 1; }
  rm -rf "$T"
}
test_steward_clears_a_5h_pace_item_after_its_reset_until_a_fresh_reading() { _reset_pace_case 5h; }
test_steward_clears_a_7d_pace_item_after_its_reset_until_a_fresh_reading() { _reset_pace_case 7d; }

_reset_sub_case() { # <window>
  _reset_fixture
  local f="$CEL_INBOX_DIR/alpha.jsonl" id i
  _reset_reading "$1" 97 5
  _steward_subscriptions >/dev/null 2>&1
  id="$(_inbox_open_fp alpha sub-claude-pi steward root)"
  [ -n "$id" ] || { echo "97% of $1 raised no subscription item"; return 1; }
  _reset_passes
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_subscriptions >/dev/null 2>&1; done
  assert_eq "$(_inbox_open_fp alpha sub-claude-pi steward root)" ""
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i)] | length' "$f")" "0"
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("cleared:"))] | length' "$f")" "1"
  assert_contains "$(jq -r 'select((.message // "") | startswith("cleared:")) | .message' "$f")" "$1 reset, no fresh reading"
  assert_eq "$(_sub_line "$(subscription_list --cached | jq -c '.[0]')")" "$1 reset, no fresh reading   unreadable: the usage endpoint could not be read - not signed in here, or it is down"
  _reset_reading "$1" 97 600
  _steward_subscriptions >/dev/null 2>&1
  [ -n "$(_inbox_open_fp alpha sub-claude-pi steward root)" ] || {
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
  _steward_subscriptions >/dev/null 2>&1
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_contains "$open" "blocked"
  assert_contains "$open" "spent its 7d window (100%)"
  _steward_usage_pace >/dev/null 2>&1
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
  _steward_subscriptions >/dev/null 2>&1
  id="$(_inbox_open_fp alpha sub-claude-pi steward root)"
  [ -n "$id" ] || { echo "a spent week raised no item"; return 1; }
  # ten minutes on, the account's read fails
  touch -d "@$(( $(date +%s) - 600 ))" "$(_sub_cache_file claude pi)"
  for i in 1 2 3; do _STEWARD_WINDOW=0 _steward_subscriptions >/dev/null 2>&1; done
  assert_eq "$(_inbox_open_fp alpha sub-claude-pi steward root)" "$id"
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("cleared:"))] | length' "$f")" "0"
  assert_contains "$(jq -s -r --arg i "$id" '[.[] | select(.kind == "update" and .ref == $i) | .message] | last // ""' "$f")" \
    "spent its 7d window (100%, last known reading"
  assert_contains "$(_sub_line "$(subscription_list --cached | jq -c '.[0]')")" "7d 100% (last known, read "
  _steward_usage_pace >/dev/null 2>&1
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
  _steward_usage_pace >/dev/null 2>&1
  msg="$(jq -r 'select(.fp == "usage-pace") | .message' "$f")"
  assert_contains "$msg" "ana@alpha.test (claude) not read since $old: needs login: cel gateway login claude - the gateway cannot refresh it (invalid grant) (last known 7d 73% not forecast)"
  if printf '%s' "$msg" | grep -q 'at reset'; then echo "forecast an unread account: $msg"; return 1; fi
  [ -n "$(_inbox_open_fp alpha usage-pace steward root)" ] || { echo "no open usage-pace item"; return 1; }
  # a fresh reading under the line takes it down
  _pace_set 10 172800
  _steward_usage_pace >/dev/null 2>&1
  assert_eq "$(_inbox_open_fp alpha usage-pace steward root)" ""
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
  _steward_usage_pace >/dev/null 2>&1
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
}

# Every step of the tick, in the tick's order (yaml_warm first, the fleet
# cache warm-up last), less gc and box, which --no-gc skips.
_STK_STEPS="yaml_warm rex_generation rex_upgrade rex_agents_down lane_duplicates agent_list sample held_prs_load review_sweep solo_sweep team_sweep clear_dead_panes root_unread afk_sweep blocked_agents mail_sweep page_feedback update_check ready_tickets quota subscriptions orch_pool usage_pace memory orphans services suite_lock servers orphan_servers orchestrators inbox_hooks sessions_note_roster stale_orchestrators serve_sweep preview_sweep unledgered_report build_daemons fleet_cache_warm"

# The names on a tick's `steward step <name> ...` lines, in order, one line.
_stk_steps() { # <stderr file>
  awk '/^steward step / { printf "%s%s", (n++ ? " " : ""), $3 }' "$1"
}

# Ticks never overlap. A tick that finds one running exits at once, with 0,
# before it touches herdr, gc or anything else.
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
  have flock || return 0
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
  for s in ready_tickets:900 stale_orchestrators:1800 preview_sweep:1800 unledgered_report:1800; do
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
  [ "${avail:-0}" -ge 4194304 ] || { echo "skipped: under 4 GiB available, the tick would override the reap window and run gc"; return 0; }
  local T rc=0 n; T="$(mktemp -d)"
  _stk_fixture
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/docker"; chmod +x "$T/bin/docker"
  CEL_STEWARD_REAP_HOURS=bad "$CEL_ROOT/bin/cel" steward > "$T/out" 2> "$T/err" || rc=$?
  assert_contains "$(cat "$T/out")" "cel gc: --reap requires a positive whole number of hours" || { cat "$T/out" "$T/err"; rm -rf "$T"; return 1; }
  n="$(sed -nE 's/^steward step gc [0-9]+ms failed \(exit ([0-9]+)\)$/\1/p' "$T/err")"
  [ -n "$n" ] || { echo "no failed gc step line:"; cat "$T/err"; rm -rf "$T"; return 1; }
  assert_eq "$n" "1" || { rm -rf "$T"; return 1; }
  assert_eq "$rc" "$n" || { rm -rf "$T"; return 1; }
  assert_eq "$(_stk_steps "$T/err")" "yaml_warm rex_generation rex_upgrade rex_agents_down lane_duplicates gc" \
    || { cat "$T/err"; rm -rf "$T"; return 1; }
  if grep -q 'tick complete' "$T/out"; then echo "the tick went on past its failing step"; rm -rf "$T"; return 1; fi
  rm -rf "$T"
}

# ---- the retired delegation ledger is never read ----------------------------
# Fan-out was retired on 2026-11-08, so a whole tick - every step `cel
# steward` runs, and the detached fleet refill it starts - must leave a
# workspace's old `.cel/delegations.json` alone, however big it is. The tick
# runs as `cel steward --no-gc` against the _stk_fixture box.
_ledger_tick() { # [tracer argv...] - one real `cel steward --no-gc` tick, refill included
  local rc=0 i pid=""
  : > "$CEL_FLEET_REFILL_LOG"; rm -f "$CEL_CACHE/fleet.json"
  timeout 60 "$@" "$CEL_ROOT/bin/cel" steward --no-gc || rc=$?
  # fleet_cache_warm hands the rebuild to a detached refill; it is part of the
  # tick, so it has finished, and written its cache, before anything is judged.
  for i in $(seq 1 120); do pid="$(head -n1 "$CEL_FLEET_REFILL_LOG" 2>/dev/null)"; [ -z "$pid" ] || break; sleep 0.5; done
  [ -n "$pid" ] || { echo "the tick started no fleet refill"; return 1; }
  for i in $(seq 1 120); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  ! kill -0 "$pid" 2>/dev/null || { echo "the fleet refill $pid did not finish within 60s"; return 1; }
  [ -s "$CEL_CACHE/fleet.json" ] || { echo "the fleet refill wrote no cache"; return 1; }
  return "$rc"
}

# Who touched it: each offending pid, then the programs it descends from.
_ledger_culprits() { # <strace -f output>
  awk '
    / = [0-9]+$/ && (/(clone3?|v?fork)\(/ || /<\.\.\. (clone3?|v?fork) resumed>/) { parent[$NF] = $1 }
    / execve\(/ && !/ = -1 / { a = $0; sub(/^[0-9]+ execve\(/, "", a); cmd[$1] = substr(a, 1, 220) }
    /delegations\.json/ && !/ execve\(/ { bad[$1] = 1 }
    END { for (p in bad) { printf "  pid %s", p; q = p
            while (q != "") { if (q in cmd) printf "\n    <- %s", cmd[q]; q = (q in parent) ? parent[q] : "" }
            printf "\n" } }' "$1"
}

test_regression_steward_tick_never_reads_the_retired_delegation_ledger() {
  local T; T="$(mktemp -d)"
  _stk_fixture
  # The fleet cache ON, as on a box, so the tick's warm-up really refills.
  export CEL_FLEET_CACHE_SECS=30 CEL_FLEET_REFILL_LOG="$T/refill.log"
  # A big ledger whose every row is long over: what a retired box keeps.
  local led="$T/alpha/.cel/delegations.json"
  jq -n '[range(2000) | {id: "WG-\(.)-x", ticket: "WG-\(.)", repo: "widget", branch: "WG-\(.)-x",
    pane: "w:p\(.)", worktree: "/nonexistent/wg-\(.)", state: (["landed", "released", "abandoned"][. % 3])}]' > "$T/ledger.json"
  assert_eq "$(jq length "$T/ledger.json")" "2000" || { rm -rf "$T"; return 1; }
  local out rc sum

  # A: the ledger is a DIRECTORY holding the big ledger as a sentinel. A
  # reader guarded by `[ -f ]` sees nothing; any open or jq of it errors.
  mkdir "$led"; cp "$T/ledger.json" "$led/sentinel"; sum="$(cksum < "$led/sentinel")"
  rc=0; out="$(_ledger_tick 2>&1)" || rc=$?
  assert_eq "$rc" "0" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "tick complete" || { rm -rf "$T"; return 1; }
  if printf '%s' "$out" | grep -q delegations; then echo "the tick spoke of the ledger: $out"; rm -rf "$T"; return 1; fi
  [ "$(ls -A "$led")" = sentinel ] && [ "$(cksum < "$led/sentinel")" = "$sum" ] \
    || { echo "the tick changed the ledger directory"; rm -rf "$T"; return 1; }
  rm -rf "$led"

  # B: a regular-file ledger, every access to it watched - by strace, else
  # inotifywait, else its access time (relatime moves an atime older than the
  # mtime on any read).
  cp "$T/ledger.json" "$led"
  local method=atime iw="" i
  if command -v strace >/dev/null 2>&1 && strace -f -qq -e trace=%file -o /dev/null true >/dev/null 2>&1; then
    method=strace
  elif command -v inotifywait >/dev/null 2>&1; then
    method=inotifywait
  fi
  echo "ledger-read check: $method"
  case "$method" in
    strace)
      rc=0; out="$(_ledger_tick strace -f -qq -s 200 -e trace=%file,%process -o "$T/strace" 2>&1)" || rc=$? ;;
    inotifywait)
      inotifywait -m -e access,open --format '%e %w%f' "$led" > "$T/inotify" 2> "$T/inotify.err" & iw=$!
      for i in $(seq 1 50); do grep -q 'Watches established' "$T/inotify.err" && break; sleep 0.1; done
      grep -q 'Watches established' "$T/inotify.err" || { echo "inotifywait never watched the ledger"; rm -rf "$T"; return 1; }
      rc=0; out="$(_ledger_tick 2>&1)" || rc=$?
      kill "$iw" 2>/dev/null || true; wait "$iw" 2>/dev/null || true ;;
    atime)
      printf 'x\n' > "$T/alpha/.cel/probe"; touch -a -d @0 "$T/alpha/.cel/probe"; cat "$T/alpha/.cel/probe" >/dev/null
      [ "$(stat -c %X "$T/alpha/.cel/probe")" != 0 ] \
        || { echo "no strace, no inotifywait, and this filesystem keeps no access times: nothing can see a read"; rm -rf "$T"; return 1; }
      touch -a -d @0 "$led"
      assert_eq "$(stat -c %X "$led")" "0" || { rm -rf "$T"; return 1; }
      rc=0; out="$(_ledger_tick 2>&1)" || rc=$? ;;
  esac
  assert_eq "$rc" "0" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "tick complete" || { rm -rf "$T"; return 1; }
  if printf '%s' "$out" | grep -q delegations; then echo "the tick spoke of the ledger: $out"; rm -rf "$T"; return 1; fi
  case "$method" in
    strace)
      # the trace saw the tick walk this very workspace...
      grep -qF "$T/alpha/workspace.yaml" "$T/strace" || { echo "the trace never saw the workspace"; rm -rf "$T"; return 1; }
      # ...and never once touch the ledger in it
      if grep -q 'delegations\.json' "$T/strace"; then
        echo "the tick touched the ledger:"; grep 'delegations\.json' "$T/strace" | grep -v ' execve(' | head -n 5
        _ledger_culprits "$T/strace"; rm -rf "$T"; return 1
      fi ;;
    inotifywait)
      [ ! -s "$T/inotify" ] || { echo "the tick touched the ledger:"; head -n 5 "$T/inotify"; rm -rf "$T"; return 1; } ;;
    atime)
      assert_eq "$(stat -c %X "$led")" "0" || { echo "the tick read the ledger (its atime moved)"; rm -rf "$T"; return 1; } ;;
  esac
  rm -rf "$T"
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
  source "$CEL_ROOT/lib/inbox.sh"
  _decision_card alpha d1 '[{"ref":"widget#7"},{"ref":"widget#9"},{"ref":"widget#11"},{"ref":"widget#12"}]' > "$(_inbox_file alpha)"
}
_decision_card() { # <ws> <id> <prs-json>: an open owner decision, as `cel decide ask` records it
  jq -nc --arg id "$2" --argjson prs "$3" '{id: $id, ts: "2020-01-01T00:00:00+00:00", to: "owner", from: "bundle-orch",
    asker: "bundle-orch", kind: "decision", title: ("top up the review bot account " + $id), options: [], context: "x", blocks: "", prs: $prs}'
}
_decision_sweep_mail() {
  PATH="$T/bin:$PATH" _steward_review_sweep "$LIVE_ROSTER" >/dev/null 2>&1
  cmd_inbox read --for bundle-orch --workspace alpha --all 2>/dev/null
}

test_no_steward_nudge_of_any_kind_for_a_pr_linked_to_an_open_decision() {
  _decision_pr_fixture
  local mail; mail="$(_decision_sweep_mail)"
  local n; for n in 7 9 11 12; do
    assert_eq "$(printf '%s\n' "$mail" | grep -c "PR #$n " || true)" "0" || { echo "PR #$n was nudged under an open decision"; rm -rf "$T"; return 1; }
  done
  # unlinked PRs in the same repo are still findings
  assert_contains "$mail" "PR #8 on widget has FAILING checks"
  assert_contains "$mail" "PR #10 on widget is APPROVED"
  # and the held ones spent no dedup window: nothing recorded against them
  # (the gh stub lists the same PRs for gadget, which no decision links)
  assert_eq "$(grep -cE '^someone/widget#(7|9|11|12)-' "$T/state" || true)" "0"
  assert_eq "$(grep -cE '^someone/gadget#(7|9|11|12)-' "$T/state")" "7"
  rm -rf "$T"
}

test_pr_nudges_resume_once_the_linked_decision_is_withdrawn_or_answered() {
  local how
  for how in withdrawn answered; do
    _decision_pr_fixture
    printf '%s\n' "{\"id\":\"r1\",\"ts\":\"2020-01-02T00:00:00+00:00\",\"kind\":\"resolution\",\"ref\":\"d1\",\"by\":\"bundle-orch\",\"to\":\"owner\",\"message\":\"$how\"}" \
      >> "$(_inbox_file alpha)"
    local mail; mail="$(_decision_sweep_mail)"
    assert_contains "$mail" "PR #7 on widget has FAILING checks" || { rm -rf "$T"; return 1; }
    assert_contains "$mail" "PR #9 on widget is APPROVED" || { rm -rf "$T"; return 1; }
    assert_contains "$mail" "PR #11 on widget has changes requested" || { rm -rf "$T"; return 1; }
    assert_contains "$mail" "PR #12 on widget (noticket) has no" || { rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}

# Only the explicit --pr link counts: free text naming a PR never holds it.
# The link may come from ANY workspace's open decision, in every form --pr
# accepts, matched on the repo's identity (owner/name, case-insensitive): a
# declared name resolves through ITS workspace's url, so another workspace's
# bare `widget#7` - a repo it does not declare - names nothing here.
test_a_decision_holds_a_pr_by_repo_identity_from_any_workspace() {
  _decision_pr_fixture
  printf '%s\n' '{"id":"d1","ts":"2020-01-01T00:00:00+00:00","to":"owner","from":"bundle-orch","asker":"bundle-orch","kind":"decision","title":"widget: see gadget#7","options":[],"context":"widget #7 of the other board","blocks":"widget#7"}' \
    > "$(_inbox_file alpha)"
  mkdir -p "$T/beta"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  printf 'name: beta\nrepos:\n  - {name: wdg, url: "https://github.com/Someone/Widget.git"}\n' > "$T/beta/workspace.yaml"
  _decision_card beta d2 '[{"ref":"widget#8"},{"ref":"someone/widget#7"},{"ref":"wdg#9"}]' > "$(_inbox_file beta)"
  # a workspace the registry does not list yet still holds a mailbox of record
  _decision_card gamma d3 '[{"ref":"git@github.com:SOMEONE/widget.git#11"},{"ref":"https://github.com/someone/widget#12"},{"ref":"someone/gadget#10"}]' \
    > "$(_inbox_file gamma)"
  local mail; mail="$(_decision_sweep_mail)"
  local n; for n in 7 9 11 12; do
    assert_eq "$(printf '%s\n' "$mail" | grep -c "PR #$n " || true)" "0" || { echo "PR #$n was not held"; rm -rf "$T"; return 1; }
  done
  # beta's bare widget#8 is not this widget; gadget#10 is another repo
  assert_contains "$mail" "PR #8 on widget has FAILING checks"
  assert_contains "$mail" "PR #10 on widget is APPROVED"
  rm -rf "$T"
}

test_steward_pr_held_matches_the_repo_name_forms() {
  _decision_pr_fixture
  _decision_card alpha d1 '[{"ref":"widget#7"}]' > "$(_inbox_file alpha)"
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
_ul_tick() { # <row,...> - the servers this tick sees, then the report
  export CEL_SERVE_ADOPT_DATA="[$1]"
  _serve_unledgered_report >/dev/null 2>&1
}
_ul_sent_to() { grep -c "^$1 " "$T/sent"; }

test_steward_unledgered_report_is_sent_once_while_the_set_is_unchanged() {
  _ul_fixture
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 4000)"
  # memory and age drift every tick; the set does not
  _ul_tick "$(_ul_pid 3900001 /srv/demo 251 4300)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo 262 4600)"
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "root alpha" || { _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "New: node on port 5173 in /srv/demo (pid 3900001, 240MB, 4000s)" || { _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "Now 1, biggest first:" || { _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "nothing unledgered was stopped"
  _ul_down
}

test_steward_unledgered_new_server_line_goes_to_the_agent_whose_directory_it_runs_in() {
  _ul_fixture
  _ul_tick "$(_ul_pid 3900001 /srv/demo)"
  : > "$T/sent"
  # a repo checkout's server is its product agent's; a solo worktree of a repo
  # a lane owns is the lane's (ws_repo_pr_owner)
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900002 "$T/alpha/repos/widget/web" 300),$(_ul_pid 3900003 "$T/alpha/.cel/solo/bundle/CEL-x/app" 100)"
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-orch)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-builder)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  local orch lane root
  orch="$(grep '^bundle-orch ' "$T/sent")"; lane="$(grep '^bundle-builder ' "$T/sent")"; root="$(grep '^root ' "$T/sent")"
  assert_contains "$orch" "bundle-orch alpha" || { _ul_down; return 1; }
  assert_contains "$orch" "node on port 5173 in $T/alpha/repos/widget/web (pid 3900002, 300MB" || { _ul_down; return 1; }
  # its own line only: not the lane's, not the one root already knew
  case "$orch" in *CEL-x*|*/srv/demo*) echo "owner got another's line: $orch"; _ul_down; return 1 ;; esac
  assert_contains "$lane" "node on port 5173 in $T/alpha/.cel/solo/bundle/CEL-x/app" || { _ul_down; return 1; }
  case "$lane" in *repos/widget*) echo "lane got another's line: $lane"; _ul_down; return 1 ;; esac
  # root: what is new, and the whole list
  assert_contains "$root" "New: node on port 5173 in $T/alpha/repos/widget/web" || { _ul_down; return 1; }
  case "$root" in *"New: "*"/srv/demo"*"Now"*) echo "root was told an old server is new: $root"; _ul_down; return 1 ;; esac
  assert_contains "$root" "Now 3, biggest first: node on port 5173 in $T/alpha/repos/widget/web" || { _ul_down; return 1; }
  assert_contains "$root" "node on port 5173 in /srv/demo (pid 3900001" || { _ul_down; return 1; }
  # and nobody hears of them again
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900002 "$T/alpha/repos/widget/web" 310),$(_ul_pid 3900003 "$T/alpha/.cel/solo/bundle/CEL-x/app" 90)"
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 3
  _ul_down
}

test_steward_unledgered_gone_server_is_reported_once_and_counts_as_new_when_back() {
  _ul_fixture
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900002 /srv/shop 120)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo)"
  assert_eq "$(_ul_sent_to root)" 2 || { cat "$T/sent"; _ul_down; return 1; }
  local gone; gone="$(sed -n 2p "$T/sent")"
  assert_contains "$gone" "Gone: node on port 5173 in /srv/shop." || { _ul_down; return 1; }
  case "$gone" in *"New:"*) echo "a gone-only change listed something new: $gone"; _ul_down; return 1 ;; esac
  assert_contains "$gone" "Now 1, biggest first: node on port 5173 in /srv/demo" || { _ul_down; return 1; }
  # back again: new, once
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900007 /srv/shop 120)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900007 /srv/shop 125)"
  assert_eq "$(_ul_sent_to root)" 3 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(sed -n 3p "$T/sent")" "New: node on port 5173 in /srv/shop (pid 3900007" || { _ul_down; return 1; }
  # and everything gone is said once too
  _ul_tick ""
  _ul_tick ""
  assert_eq "$(_ul_sent_to root)" 4 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(sed -n 4p "$T/sent")" "Now 0."
  _ul_down
}

test_steward_unledgered_same_directory_with_a_new_pid_is_not_new() {
  _ul_fixture
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 4000)"
  # the dev server restarted: a new pid, a fresh age, another size
  _ul_tick "$(_ul_pid 3900042 /srv/demo 90 20)"
  _ul_tick "$(_ul_pid 3900042 /srv/demo 95 320)"
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _ul_down; return 1; }
  # another command in that directory is another server
  _ul_tick "$(_ul_pid 3900042 /srv/demo 95 320),$(printf '{"pid":3900050,"memory_mb":60,"age_seconds":5,"worktree":"/srv/demo","command":"python3 -m http.server 8000"}')"
  assert_eq "$(_ul_sent_to root)" 2 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(sed -n 2p "$T/sent")" "New: python3 http.server in /srv/demo (pid 3900050"
  _ul_down
}

# vite and next are both node: in one directory, on different ports, they are
# two servers - each new on its own, and one leaving is reported. With no port
# known the script tells them apart.
test_steward_unledgered_two_node_servers_in_one_directory_are_two() {
  _ul_fixture
  local vite next
  vite='{"pid":3900001,"port":5173,"memory_mb":240,"age_seconds":400,"worktree":"/srv/app","command":"node /srv/app/node_modules/.bin/vite --port 5173"}'
  next='{"pid":3900002,"port":3000,"memory_mb":500,"age_seconds":300,"worktree":"/srv/app","command":"node /srv/app/node_modules/.bin/next dev -p 3000"}'
  _ul_tick "$vite"
  _ul_tick "$vite,$next"
  assert_eq "$(_ul_sent_to root)" 2 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(sed -n 2p "$T/sent")" "New: node on port 3000 in /srv/app (pid 3900002" || { _ul_down; return 1; }
  assert_contains "$(sed -n 2p "$T/sent")" "Now 2" || { _ul_down; return 1; }
  # next restarts on its port: the same server
  _ul_tick "$vite,${next/3900002/3900099}"
  assert_eq "$(_ul_sent_to root)" 2 || { cat "$T/sent"; _ul_down; return 1; }
  # vite leaves: said
  _ul_tick "${next/3900002/3900099}"
  assert_eq "$(_ul_sent_to root)" 3 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(sed -n 3p "$T/sent")" "Gone: node on port 5173 in /srv/app." || { _ul_down; return 1; }
  # no port: told apart by script, kept across a restart
  : > "$T/sent"; _ul_tick ""; : > "$T/sent"
  _ul_tick '{"pid":3900010,"memory_mb":90,"age_seconds":9,"worktree":"/srv/app","command":"node --inspect a.js"},{"pid":3900011,"memory_mb":80,"age_seconds":9,"worktree":"/srv/app","command":"node b.js"}'
  _ul_tick '{"pid":3900020,"memory_mb":90,"age_seconds":2,"worktree":"/srv/app","command":"node --inspect a.js"},{"pid":3900011,"memory_mb":80,"age_seconds":19,"worktree":"/srv/app","command":"node b.js"}'
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "New: node a.js in /srv/app (pid 3900010, 90MB, 9s); node b.js in /srv/app"
  _ul_down
}

# Owner by git identity: a repo symlinked into repos/ from a checkout elsewhere
# (the server's cwd is resolved, so it is outside the workspace) and a review
# worktree beside that checkout are both the repo's - here its declared lane.
test_steward_unledgered_symlinked_repo_and_sibling_worktree_route_to_the_repo_owner() {
  _ul_fixture
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots/web")" "alpha bundle-builder" || { _ul_down; return 1; }
  assert_eq "$(_serve_dir_owner "$T/elsewhere/slots-worktrees/review/web")" "alpha bundle-builder" || { _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 "$T/elsewhere/slots/web" 300),$(_ul_pid 3900002 "$T/elsewhere/slots-worktrees/review/web" 200)"
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-builder)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  local lane; lane="$(grep '^bundle-builder ' "$T/sent")"
  assert_contains "$lane" "bundle-builder alpha" || { _ul_down; return 1; }
  assert_contains "$lane" "node on port 5173 in $T/elsewhere/slots/web (pid 3900001" || { _ul_down; return 1; }
  assert_contains "$lane" "in $T/elsewhere/slots-worktrees/review/web (pid 3900002" || { _ul_down; return 1; }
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
  # and a report with an empty path goes to root alone
  ( cd "$T/elsewhere/slots" && _ul_tick '{"pid":3900001,"port":5173,"memory_mb":9,"age_seconds":9,"worktree":"","command":"node x"}' )
  assert_eq "$(_ul_sent_to bundle-builder)" 0 || { cat "$T/sent"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to root)" 1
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
  _ul_tick "$(_ul_pid 3900001 "$T/elsewhere/slots-local-cf-data/config" 300)"
  assert_eq "$(_ul_sent_to bundle-builder)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  case "$(cat "$T/sent")" in *"Outside every workspace"*) echo "said outside: $(cat "$T/sent")"; _ul_down; return 1 ;; esac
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

# Each repo's common dir is asked of git once per tick, however many servers.
test_steward_unledgered_repo_common_dirs_are_read_once_per_tick() {
  _ul_fixture
  mkdir -p "$T/bin"; : > "$T/git.log"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/git.log"\nexec %s "$@"\n' "$T" "$(command -v git)" > "$T/bin/git"; chmod +x "$T/bin/git"
  PATH="$T/bin:$PATH" _ul_tick "$(_ul_pid 3900001 "$T/elsewhere/slots/web"),$(_ul_pid 3900002 "$T/elsewhere/slots-worktrees/review/web" 100 50),$(_ul_pid 3900003 "$T/alpha/.cel/solo/bundle/CEL-x/app" 100 60)"
  assert_eq "$(grep -c "$T/alpha/repos/slots " "$T/git.log")" 1 || { cat "$T/git.log"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-builder)" 1
  _ul_down
}

# The one-time re-key: state written under the old dir+command keys gives one
# message - those keys gone, the same servers new - and an owner line still
# owed under an old key is dropped (intended: the new key's owner is owed it).
test_steward_unledgered_old_keys_rekey_in_one_message() {
  _ul_fixture
  printf '{"dir:/srv/app node":{"name":"node in /srv/app"},"dir:%s/alpha/products/bundle node":{"name":"node in %s/alpha/products/bundle","owed":"alpha bundle-orch"}}\n' "$T" "$T" \
    > "$CEL_SERVE_STATE/unledgered-reported.json"
  _ul_tick "$(_ul_pid 3900001 /srv/app)"
  _ul_tick "$(_ul_pid 3900001 /srv/app)"
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "New: node on port 5173 in /srv/app (pid 3900001" || { _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "Gone: node in /srv/app; node in $T/alpha/products/bundle." || { _ul_down; return 1; }
  assert_eq "$(jq -c 'keys' "$CEL_SERVE_STATE/unledgered-reported.json")" '["dir:/srv/app node port 5173"]'
  _ul_down
}

# A server in no workspace goes to the root of the box's first workspace in
# registry ORDER (not by name), and the message says which.
test_steward_unledgered_server_outside_every_workspace_names_the_root_told() {
  _ul_fixture
  _ul_tick "$(_ul_pid 3900001 /srv/demo)"
  assert_contains "$(cat "$T/sent")" "Outside every workspace, so reported to workspace alpha's root (the first in the registry): node on port 5173 in /srv/demo." || { _ul_down; return 1; }
  mkdir -p "$T/zeta"; printf 'name: zeta\nrepos: []\n' > "$T/zeta/workspace.yaml"
  printf 'workspaces:\n  zeta: {path: "%s/zeta"}\n  alpha: {path: "%s/alpha"}\n' "$T" "$T" > "$CEL_REGISTRY"
  assert_eq "$(_serve_dir_owner /srv/shop)" "zeta root outside" || { _ul_down; return 1; }
  : > "$T/sent"
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900002 /srv/shop 100)"
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "root zeta" || { _ul_down; return 1; }
  assert_contains "$(cat "$T/sent")" "Outside every workspace, so reported to workspace zeta's root (the first in the registry): node on port 5173 in /srv/shop."
  _ul_down
}

# Root's summary lists every new server; one routed to another agent says who
# was told, so root does not read it as its own.
test_steward_unledgered_summary_says_who_was_told_of_each_new_server() {
  _ul_fixture
  _ul_tick "$(_ul_pid 3900001 "$T/elsewhere/slots/web" 300),$(_ul_pid 3900002 /srv/demo 200)"
  assert_contains "$(grep '^root ' "$T/sent")" "New: node on port 5173 in $T/elsewhere/slots/web (pid 3900001, 300MB, 4000s), told bundle-builder (alpha); node on port 5173 in /srv/demo (pid 3900002, 200MB, 4000s)." || { cat "$T/sent"; _ul_down; return 1; }
  _ul_down
}

# A send that failed was not a report: the change is offered again on the next
# tick, and once it is delivered it is not repeated. A unit is known by name.
test_steward_unledgered_change_root_did_not_get_is_retried() {
  _ul_fixture
  touch "$T/inbox-down"
  _ul_tick '{"unit":"vite-old","pid":3900001,"memory_mb":240,"age_seconds":4000,"worktree":"/srv/old","command":"vite"}'
  rm -f "$T/inbox-down"
  _ul_tick '{"unit":"vite-old","pid":3900002,"memory_mb":200,"age_seconds":40,"worktree":"/srv/old","command":"vite"}'
  _ul_tick '{"unit":"vite-old","pid":3900003,"memory_mb":210,"age_seconds":340,"worktree":"/srv/old","command":"vite"}'
  assert_eq "$(_ul_sent_to root)" 2 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(sed -n 2p "$T/sent")" "New: vite-old in /srv/old (pid 3900002, 200MB, 40s)"
  _ul_down
}

# An owner that could not be told is tried again; root is not re-sent.
test_steward_unledgered_owner_note_not_delivered_is_retried_alone() {
  _ul_fixture
  cmd_inbox() {
    local to="$2" msg="$3" ws=""; shift 3
    while [ $# -gt 0 ]; do [ "$1" = --workspace ] && ws="$2"; shift; done
    printf '%s %s\t%s\n' "$to" "$ws" "$msg" >> "$T/sent"; [ "$to" = root ] || [ ! -e "$T/inbox-down" ]
  }
  touch "$T/inbox-down"
  _ul_tick "$(_ul_pid 3900002 "$T/alpha/products/bundle")"
  rm -f "$T/inbox-down"
  _ul_tick "$(_ul_pid 3900002 "$T/alpha/products/bundle")"
  _ul_tick "$(_ul_pid 3900002 "$T/alpha/products/bundle")"
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-orch)" 2 || { cat "$T/sent"; _ul_down; return 1; }
  _ul_down
}

# --- the age floor: a server is New only once up 15 min (CEL_UNLEDGERED_MIN_AGE_MIN)
# A worker's dev server restarting every few minutes, a test server: never
# reported, and so never Gone either.
test_steward_unledgered_server_gone_before_15_minutes_sends_nothing() {
  _ul_fixture; unset CEL_UNLEDGERED_MIN_AGE_MIN
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 30)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 600)"
  _ul_tick ""
  _ul_tick ""
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 0 || { cat "$T/sent"; _ul_down; return 1; }
  assert_eq "$(jq -c . "$CEL_SERVE_STATE/unledgered-reported.json" 2>/dev/null || printf '{}')" '{}'
  _ul_down
}

test_steward_unledgered_server_reaching_15_minutes_is_new_once_then_gone_once() {
  _ul_fixture; unset CEL_UNLEDGERED_MIN_AGE_MIN
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 600)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 899)"
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 0 || { cat "$T/sent"; _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 900)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo 250 1200)"
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(sed -n 1p "$T/sent")" "New: node on port 5173 in /srv/demo (pid 3900001, 240MB, 900s)" || { _ul_down; return 1; }
  # a young server beside it is neither new nor in the list
  _ul_tick "$(_ul_pid 3900001 /srv/demo 250 1500),$(_ul_pid 3900002 /srv/shop 99 60)"
  _ul_tick ""
  _ul_tick ""
  assert_eq "$(_ul_sent_to root)" 2 || { cat "$T/sent"; _ul_down; return 1; }
  assert_contains "$(sed -n 2p "$T/sent")" "Gone: node on port 5173 in /srv/demo." || { _ul_down; return 1; }
  case "$(cat "$T/sent")" in *"/srv/shop"*) echo "a young server was reported: $(cat "$T/sent")"; _ul_down; return 1 ;; esac
  _ul_down
}

# Identity is the key, as before: a reported server restarted under its key
# (new pid, age reset) is still the one server - not Gone, not New again.
test_steward_unledgered_reported_server_restarted_young_is_not_reported_again() {
  _ul_fixture; unset CEL_UNLEDGERED_MIN_AGE_MIN
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 1000)"
  _ul_tick "$(_ul_pid 3900042 /srv/demo 90 5)"
  _ul_tick "$(_ul_pid 3900042 /srv/demo 95 1000)"
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _ul_down; return 1; }
  assert_eq "$(jq -c 'keys' "$CEL_SERVE_STATE/unledgered-reported.json")" '["dir:/srv/demo node port 5173"]'
  _ul_down
}

test_steward_unledgered_min_age_env_override() {
  _ul_fixture; export CEL_UNLEDGERED_MIN_AGE_MIN=2
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 119)"
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 0 || { cat "$T/sent"; _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 120)"
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  # junk falls back to the default 15
  : > "$T/sent"; _ul_tick ""; : > "$T/sent"; export CEL_UNLEDGERED_MIN_AGE_MIN=abc
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 600)"
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 0 || { cat "$T/sent"; _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 900)"
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _ul_down; return 1; }
  _ul_down
}

# --- a solo PR sent back: the recorded `changes` verdict -------------------------
# `cel solo review ... changes` lands in .cel/solo-reviews.json and never on the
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
  cmd_inbox() { printf '%s\n' "$*" >> "$T/mail"; }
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

# --- idle build-tool daemons: reported once per pid+start to their owner -------
# A /proc fixture: uptime, and per pid stat (state, ppid, utime, stime,
# starttime), cmdline, status (VmRSS), cwd and environ. CLK_TCK is pinned by
# a getconf shim on PATH; kill/pkill shims record any signal.
_bd_fixture() {
  _ul_fixture
  export CEL_STEWARD_STATE="$T/steward-state"
  mkdir -p "$T/bin" "$T/gradle/daemon/8.10" "$T/alpha/repos/widget/app"
  printf '#!/usr/bin/env bash\necho 100\n' > "$T/bin/getconf"
  printf '#!/usr/bin/env bash\necho "$@" >> "%s/signalled"\n' "$T" > "$T/bin/kill"
  printf '#!/usr/bin/env bash\necho "$@" >> "%s/signalled"\n' "$T" > "$T/bin/pkill"
  chmod +x "$T/bin/getconf" "$T/bin/kill" "$T/bin/pkill"
  kill() { echo "$@" >> "$T/signalled"; }
  _bd_uptime 10000
}
_bd_uptime() { printf '%s.00 1.00\n' "$1" > "$T/proc/uptime"; }
_bd_proc() { # <pid> <ppid> <cputicks> <start-s> <cwd> <state> <argv...>
  local pid="$1" ppid="$2" cpu="$3" start="$4" cwd="$5" st="$6" d; shift 6; d="$T/proc/$pid"
  mkdir -p "$d"
  printf '%s (%s) %s %s 1 1 0 -1 0 0 0 0 0 %s 0 0 0 20 0 40 0 %s 0 0\n' "$pid" "${BD_COMM:-java}" "$st" "$ppid" "$cpu" "$((start * 100))" > "$d/stat"
  printf '%s\0' "$@" > "$d/cmdline"
  printf 'Name:\tjava\nPPid:\t%s\nVmRSS:\t  819200 kB\n' "$ppid" > "$d/status"
  [ -e "$d/environ" ] || : > "$d/environ"
  rm -f "$d/cwd"; ln -s "$cwd" "$d/cwd"
}
_bd_env() { printf '%s\0' "$2" "PATH=/usr/bin" > "$T/proc/$1/environ"; }
_bd_gradle() { # <pid> <ppid> <cputicks> [start-s]
  _bd_proc "$1" "$2" "$3" "${4:-100}" "$T/gradle/daemon/8.10" S /usr/bin/java -Xmx2g -cp /g/gradle-launcher.jar \
    org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.10
}
_bd_kotlin() { # <pid> <ppid> <cputicks> [start-s] [cwd]
  _bd_proc "$1" "$2" "$3" "${4:-100}" "${5:-$T/alpha/repos/widget/app}" S /usr/bin/java -cp /k/kotlin-daemon.jar \
    org.jetbrains.kotlin.daemon.KotlinCompileDaemon --daemon-runFilesPath /tmp/k
}
_bd_tick() { PATH="$T/bin:$PATH" _steward_build_daemons >/dev/null 2>&1; }
_bd_done() { # asserts nothing was signalled, then tears down
  [ ! -e "$T/signalled" ] || { echo "a process was signalled: $(cat "$T/signalled")"; _ul_down; return 1; }
  _ul_down
}

test_steward_idle_gradle_daemon_is_reported_once_to_its_cel_inbox_me_ancestor() {
  _bd_fixture
  # an agent shell (carries CEL_INBOX_ME) ran ./gradlew in the repo; the
  # daemon still runs under it
  _bd_proc 500 1 0 50 "$T/alpha/repos/widget" S bash
  _bd_env 500 CEL_INBOX_ME=bundle-orch
  _bd_proc 510 500 0 90 "$T/alpha/repos/widget" S /bin/sh ./gradlew build
  _bd_gradle 4242 510 5000
  _bd_tick
  # one sample is no CPU history: nothing yet
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 0 || { cat "$T/sent"; _bd_done; return 1; }
  _bd_uptime 10300; _bd_gradle 4242 510 5050
  _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _bd_done; return 1; }
  local line; line="$(cat "$T/sent")"
  assert_contains "$line" "bundle-orch alpha" || { _bd_done; return 1; }
  assert_contains "$line" "idle Gradle daemon pid 4242, 800 MB, idle 5 min, cwd $T/gradle/daemon/8.10: stop it with ./gradlew --stop in $T/alpha/repos/widget or kill 4242" || { _bd_done; return 1; }
  # idle on: said once; busy (CPU) then idle again: still not again
  _bd_uptime 10600; _bd_gradle 4242 510 5060; _bd_tick
  _bd_uptime 10900; _bd_gradle 4242 510 9000; _bd_tick
  _bd_uptime 11200; _bd_gradle 4242 510 9001; _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _bd_done; return 1; }
  _bd_done
}

test_steward_busy_build_daemon_is_not_reported() {
  _bd_fixture
  _bd_kotlin 4300 1 1000
  _bd_env 4300 CEL_INBOX_ME=bundle-orch
  _bd_gradle 4301 1 1000
  _bd_env 4301 CEL_INBOX_ME=bundle-orch
  _bd_proc 4302 4301 10 5000 /tmp S /usr/bin/java -cp /g/w.jar worker.org.gradle.process.internal.worker.GradleWorkerMain 'Gradle Worker 1'
  _bd_tick
  # 4300 burns CPU; 4301 has a live worker child; neither is idle
  _bd_uptime 10300; _bd_kotlin 4300 1 9000; _bd_gradle 4301 1 1000
  _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 0 || { cat "$T/sent"; _bd_done; return 1; }
  # the worker is a zombie: no longer a live child, so 4301 is idle; a
  # GradleWorkerMain itself is never reported
  _bd_proc 4302 4301 10 5000 /tmp Z /usr/bin/java -cp /g/w.jar worker.org.gradle.process.internal.worker.GradleWorkerMain
  _bd_uptime 10600; _bd_kotlin 4300 1 9001; _bd_gradle 4301 1 1000
  _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 2 || { cat "$T/sent"; _bd_done; return 1; }
  assert_contains "$(cat "$T/sent")" "idle Gradle daemon pid 4301" || { _bd_done; return 1; }
  assert_contains "$(cat "$T/sent")" "stop it with ./gradlew --stop in its project or kill 4301" || { _bd_done; return 1; }
  assert_contains "$(cat "$T/sent")" "idle Kotlin daemon pid 4300" || { _bd_done; return 1; }
  case "$(cat "$T/sent")" in *"pid 4302"*) echo "a worker was reported"; _bd_done; return 1 ;; esac
  _bd_done
}

test_steward_build_daemon_under_the_idle_minimum_is_not_reported() {
  _bd_fixture
  # started at 9000s, now 10000s: 16 min old
  _bd_kotlin 4400 1 100 9000
  _bd_env 4400 CEL_INBOX_ME=bundle-orch
  _bd_tick
  _bd_uptime 10300; _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 0 || { cat "$T/sent"; _bd_done; return 1; }
  # the minimum is configurable
  _bd_uptime 10600; CEL_BUILD_DAEMON_IDLE_MIN=10 _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _bd_done; return 1; }
  _bd_done
}

test_steward_build_daemon_reused_pid_with_a_new_start_is_a_new_daemon() {
  _bd_fixture
  _bd_kotlin 4500 1 100 100
  _bd_env 4500 CEL_INBOX_ME=bundle-orch
  _bd_tick; _bd_uptime 10300; _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _bd_done; return 1; }
  # the daemon died and its pid came back as another daemon: no history yet,
  # then reported afresh
  _bd_kotlin 4500 1 50 200
  _bd_uptime 10600; _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 1 || { cat "$T/sent"; _bd_done; return 1; }
  _bd_uptime 10900; _bd_tick
  assert_eq "$(wc -l < "$T/sent" | tr -d ' ')" 2 || { cat "$T/sent"; _bd_done; return 1; }
  # state holds only live daemons: the old start is pruned, and a dead pid too
  assert_eq "$(awk '{print $1}' "$CEL_STEWARD_STATE.build-daemons")" "4500:20000" || { _bd_done; return 1; }
  rm -rf "$T/proc/4500"; _bd_uptime 11200; _bd_tick
  assert_eq "$(grep -c . "$CEL_STEWARD_STATE.build-daemons" || true)" 0 || { _bd_done; return 1; }
  _bd_done
}

# No CEL_INBOX_ME anywhere: the daemon's directory decides, through the
# resolver the unledgered-server report uses - a checkout of a lane's repo is
# the lane's; a Gradle daemon's own dir, outside every workspace, is root's.
test_steward_build_daemon_without_cel_inbox_me_is_routed_by_its_cwd() {
  _bd_fixture
  _bd_kotlin 4600 1 100 100 "$T/elsewhere/slots/web"
  _bd_gradle 4601 1 100 100
  _bd_tick; _bd_uptime 10300; _bd_tick
  assert_eq "$(_ul_sent_to bundle-builder)" 1 || { cat "$T/sent"; _bd_done; return 1; }
  assert_contains "$(grep '^bundle-builder ' "$T/sent")" "bundle-builder alpha" || { _bd_done; return 1; }
  assert_contains "$(grep '^bundle-builder ' "$T/sent")" "idle Kotlin daemon pid 4600, 800 MB, idle 5 min, cwd $T/elsewhere/slots/web: stop it with kill 4600" || { _bd_done; return 1; }
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _bd_done; return 1; }
  assert_contains "$(grep '^root ' "$T/sent")" "root alpha" || { _bd_done; return 1; }
  assert_contains "$(grep '^root ' "$T/sent")" "idle Gradle daemon pid 4601" || { _bd_done; return 1; }
  _bd_done
}

# The daemon note reads the repos and their common dirs once per tick, as the
# unledgered report does, however many daemons it routes.
test_steward_build_daemon_owners_read_repo_common_dirs_once_per_tick() {
  _bd_fixture
  : > "$T/git.log"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/git.log"\nexec %s "$@"\n' "$T" "$(command -v git)" > "$T/bin/git"; chmod +x "$T/bin/git"
  _bd_kotlin 4900 1 100 100 "$T/elsewhere/slots/web"
  _bd_kotlin 4901 1 100 150 "$T/elsewhere/slots-worktrees/review/web"
  _bd_tick; _bd_uptime 10300; : > "$T/git.log"; _bd_tick
  assert_eq "$(_ul_sent_to bundle-builder)" 2 || { cat "$T/sent"; _bd_done; return 1; }
  assert_eq "$(grep -c "$T/alpha/repos/slots " "$T/git.log")" 1 || { cat "$T/git.log"; _bd_done; return 1; }
  _bd_done
}

# A send that fails everywhere (root too) is not a report: offered again next tick.
test_steward_idle_build_daemon_undelivered_is_retried() {
  _bd_fixture
  _bd_kotlin 4700 1 100
  _bd_env 4700 CEL_INBOX_ME=bundle-orch
  _bd_tick
  : > "$T/inbox-down"; _bd_uptime 10300; _bd_tick
  rm -f "$T/inbox-down"; _bd_uptime 10600; _bd_tick
  _bd_uptime 10900; _bd_tick
  assert_eq "$(_ul_sent_to bundle-orch)" 2 || { cat "$T/sent"; _bd_done; return 1; }
  assert_contains "$(grep '^bundle-orch ' "$T/sent" | tail -n1)" "idle 10 min" || { cat "$T/sent"; _bd_done; return 1; }
  _bd_done
}

# Records "<to> <fp>" per send; a mailbox listed in $T/missing refuses.
_bd_fp_inbox() {
  cmd_inbox() {
    local to="$2" msg="$3" fp=""; shift 3
    while [ $# -gt 0 ]; do [ "$1" = --fp ] && fp="$2"; shift; done
    printf '%s %s\t%s\n' "$to" "$fp" "$msg" >> "$T/sent"
    ! grep -qxF -- "$to" "$T/missing" 2>/dev/null
  }
}

# Two idle daemons, one owner: two inbox items, never folded into one.
test_steward_two_idle_build_daemons_to_one_owner_are_two_items() {
  _bd_fixture; _bd_fp_inbox
  _bd_kotlin 4800 1 100 100
  _bd_kotlin 4801 1 100 150
  _bd_env 4800 CEL_INBOX_ME=bundle-orch; _bd_env 4801 CEL_INBOX_ME=bundle-orch
  _bd_tick; _bd_uptime 10300; _bd_tick
  assert_eq "$(cut -f1 "$T/sent" | sort -u | tr '\n' ' ')" "bundle-orch idle-build-daemon-4800-10000 bundle-orch idle-build-daemon-4801-15000 " || { cat "$T/sent"; _bd_done; return 1; }
  assert_contains "$(cat "$T/sent")" "kill 4800 (check it is still a GradleDaemon / KotlinCompileDaemon first)" || { _bd_done; return 1; }
  _bd_done
}

# A Gradle daemon whose only live child is the Kotlin daemon is idle; a
# process whose stat comm is not java is never read as a daemon.
test_steward_gradle_daemon_with_a_kotlin_daemon_child_is_idle() {
  _bd_fixture
  _bd_gradle 4900 1 100
  _bd_env 4900 CEL_INBOX_ME=bundle-orch
  _bd_kotlin 4901 4900 100
  BD_COMM=bash _bd_kotlin 4902 1 100
  _bd_env 4902 CEL_INBOX_ME=bundle-orch
  _bd_tick; _bd_uptime 10300; _bd_tick
  assert_contains "$(cat "$T/sent")" "idle Gradle daemon pid 4900" || { cat "$T/sent"; _bd_done; return 1; }
  assert_contains "$(cat "$T/sent")" "idle Kotlin daemon pid 4901" || { cat "$T/sent"; _bd_done; return 1; }
  case "$(cat "$T/sent")" in *"pid 4902"*) echo "a non-java comm was read as a daemon"; _bd_done; return 1 ;; esac
  _bd_done
}

# An owner mailbox that refuses: root is told once, and never again.
test_steward_idle_build_daemon_for_a_missing_mailbox_goes_to_root_once() {
  _bd_fixture; _bd_fp_inbox
  printf 'ghost-orch\n' > "$T/missing"
  _bd_kotlin 5000 1 100
  _bd_env 5000 CEL_INBOX_ME=ghost-orch
  _bd_tick
  _bd_uptime 10300; _bd_tick
  _bd_uptime 10600; _bd_tick
  _bd_uptime 10900; _bd_tick
  assert_eq "$(_ul_sent_to ghost-orch)" 1 || { cat "$T/sent"; _bd_done; return 1; }
  assert_eq "$(_ul_sent_to root)" 1 || { cat "$T/sent"; _bd_done; return 1; }
  assert_contains "$(grep '^root ' "$T/sent")" "Not delivered to ghost-orch, so sent to root." || { _bd_done; return 1; }
  _bd_done
}
