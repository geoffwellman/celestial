# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"
source "$CEL_ROOT/tests/lib/forgejo-stub.sh"

# THE CI RUNNERS STEP (rust/crates/cel-steward/src/steps/runners.rs), run as
# `cel steward --step ci_runners` against fake forges: Forgejo over the
# forge's curl seam (tests/lib/forgejo-stub.sh: the runners are
# tests/fixtures/forge/forgejo/actions-runners.json - linux-runner-1 online,
# mac-runner offline, gizmo-gpu busy, geoff-arm offline), GitHub through a
# gh stub (CEL_FORGE_GH) over tests/fixtures/forge/github/runners.json. The
# workspace alpha's product bundle holds widget (Forgejo, geoff/gizmo) and
# gadget (GitHub, acme/widget). What was said is read back from the mailbox.
_ago() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
_cr_box() {
  sp_setup || return 1
  local a="$SP_FX/alpha"
  mkdir -p "$a/repos" "$a/products/bundle"
  printf 'workspaces:\n  alpha: {path: "%s"}\n' "$a" > "$CEL_REGISTRY"
  cat > "$a/workspace.yaml" <<'YAML'
name: alpha
products:
  - {name: bundle, repos: [widget, gadget]}
repos:
  - {name: widget, url: "git@forgejo-ct.internal:geoff/gizmo.git", forge: forgejo, host: "http://forgejo.internal", prefix: WG}
  - {name: gadget, url: "git@github.com:acme/widget.git", prefix: GD}
YAML
  _forgejo_stub "$T"
  # GitHub: no run is queued unless the test writes $SP_FX/gh-queued.json
  # (and the jobs, $SP_FX/gh-jobs.json); every call logged to $SP_FX/gh-api.log.
  cat > "$T/bin/gh-runners" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$SP_FX/gh-api.log"
case "\$1 \$2" in
  "api repos/acme/widget/actions/runs?status=queued&per_page=100") cat "$SP_FX/gh-queued.json" 2>/dev/null || echo '{"workflow_runs":[]}' ;;
  "api repos/acme/widget/actions/runs?status=in_progress&per_page=100") echo '{"workflow_runs":[]}' ;;
  "api repos/acme/widget/actions/runs/"*"/jobs?per_page=100") cat "$SP_FX/gh-jobs.json" ;;
  "api repos/acme/widget/actions/runners?per_page=100") printf '[%s]\n' "\$(cat "$CEL_ROOT/tests/fixtures/forge/github/runners.json")" ;;
  "api repos/acme/widget") echo User ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
SH
  chmod +x "$T/bin/gh-runners"
  : > "$SP_FX/gh-api.log"
  export CEL_FORGE_GH="$T/bin/gh-runners"
}
_cr() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step ci_runners; }
# Every steward record in alpha's mailbox: "<to> <kind> <message>".
_cr_sent() { jq -r 'select(.from == "steward" or .by == "steward") | "\(.to) \(.kind) \(.message)"' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null; }
# widget's run 40, last changed <secs> ago, holding one job waiting for a
# runner labelled <labels-json>.
_cr_waiting() { # <labels-json> [secs]
  export STUB_FJ_RUNS STUB_FJ_JOBS
  STUB_FJ_RUNS="$(jq -nc --arg u "$(_ago "${2:-7200}")" '[{id: 40, status: "running", created: $u, updated: $u}]')"
  STUB_FJ_JOBS="$(jq -nc --argjson l "$1" '{"40": [{id: 400, name: "mac build", status: "waiting", runs_on: $l}]}')"
}

# A job only offline runners can take: one plain-English warning each to the
# product's builder and to root, naming the repo, the job, its labels and the
# offline runners; not again while the cause is unchanged, again when it
# changes, cleared once nothing waits, and said afresh when it returns.
test_steward_warns_of_a_job_only_offline_runners_match() {
  _cr_box || { sp_teardown; return 1; }
  _cr_waiting '["macos"]'
  _cr >/dev/null 2>&1 || { sp_teardown; return 1; }
  local sent; sent="$(_cr_sent)"
  assert_eq "$(printf '%s\n' "$sent" | cut -d' ' -f1-2 | sort | tr '\n' ' ')" "bundle-orch status root blocked " || { echo "$sent"; sp_teardown; return 1; }
  local w
  for w in "steward: CI on widget (alpha) is stuck waiting for a runner - job 'mac build' (run 40) has waited 120 minutes for a runner labelled macos" \
           "no online runner has those labels" "The runners that have them are offline: geoff-arm, mac-runner - bring one back online" \
           "See the runners with: cel ci runners widget --workspace alpha"; do
    assert_contains "$sent" "$w" || { echo "$sent"; sp_teardown; return 1; }
  done
  # the same cause: nothing new
  _cr >/dev/null 2>&1
  assert_eq "$(_cr_sent | wc -l | tr -d ' ')" 2 || { _cr_sent; sp_teardown; return 1; }
  # another cause - only mac-runner now matches - is said, onto the open items
  STUB_FJ_RUNNERS="$(jq -c '[.[] | select(.name != "geoff-arm")]' "$FJX/actions-runners.json")" _cr >/dev/null 2>&1
  assert_eq "$(_cr_sent | grep -c 'The runner that has them is offline: mac-runner - bring it back online')" 2 || { _cr_sent; sp_teardown; return 1; }
  assert_eq "$(cmd_inbox open --for root --workspace alpha | grep -c 'CI on widget')" 1 || { sp_teardown; return 1; }
  # nothing waits: cleared, and the state forgets it
  STUB_FJ_RUNS='[]' _cr >/dev/null 2>&1
  assert_eq "$(_cr_sent | grep -c 'cleared: widget: no CI job is waiting any more for a runner labelled macos')" 2 || { _cr_sent; sp_teardown; return 1; }
  assert_eq "$(cmd_inbox open --for root --workspace alpha | grep -c 'CI on widget')" 0 || { sp_teardown; return 1; }
  if grep -q '^ci-runners:' "$CEL_STEWARD_STATE"; then echo "a cleared warning stayed armed"; sp_teardown; return 1; fi
  # it returns: said again
  local before; before="$(_cr_sent | grep -c 'is stuck waiting')"
  _cr >/dev/null 2>&1
  assert_eq "$(_cr_sent | grep -c 'is stuck waiting')" "$((before + 2))" || { _cr_sent; sp_teardown; return 1; }
  # every forge call the step made was a read
  assert_eq "$(grep -vc '^GET ' "$FJ_LOG")" 0 || { cat "$FJ_LOG"; sp_teardown; return 1; }
  sp_teardown
}

# A repo no product owns (b142): the Forgejo repo is named `bundle`, which is also a product that
# lists another repo, so the warning goes to root and never to bundle-orch, the wrong product's agent.
test_steward_warns_root_not_the_wrong_products_agent_for_a_repo_no_product_owns() {
  _cr_box || { sp_teardown; return 1; }
  local a="$SP_FX/alpha"
  sed -i -e 's/repos: \[widget, gadget\]/repos: [gadget]/' -e 's/{name: widget,/{name: bundle,/' "$a/workspace.yaml"
  _cr_waiting '["macos"]'
  _cr >/dev/null 2>&1 || { sp_teardown; return 1; }
  local sent; sent="$(_cr_sent)"
  assert_contains "$sent" "CI on bundle (alpha) is stuck waiting" || { echo "$sent"; sp_teardown; return 1; }
  case "$(printf '%s\n' "$sent" | cut -d' ' -f1)" in *bundle-orch*) echo "mailed bundle-orch: $sent"; sp_teardown; return 1 ;; esac
  assert_contains "$(printf '%s\n' "$sent" | cut -d' ' -f1)" "root" || { echo "$sent"; sp_teardown; return 1; }
  sp_teardown
}

# An online or busy runner with the labels, a job not yet 30 minutes
# waiting, or one whose labels are an unevaluated expression, is no news; and
# a repo whose jobs or runners cannot be read this tick is left as it was -
# with a warning, once per cause, that it could not be read.
test_steward_says_nothing_while_a_runner_can_take_the_job() {
  _cr_box || { sp_teardown; return 1; }
  local l out
  for l in '["docker"]' '["gpu"]' '["ubuntu-latest","docker"]' '["${{ matrix.os }}"]'; do
    _cr_waiting "$l"
    _cr >/dev/null 2>&1 || { sp_teardown; return 1; }
  done
  _cr_waiting '["macos"]' 600
  : > "$FJ_LOG"
  _cr >/dev/null 2>&1
  assert_eq "$(_cr_sent | wc -l | tr -d ' ')" 0 || { _cr_sent; sp_teardown; return 1; }
  # a young job's runners are not even read
  if grep -q 'actions/runners' "$FJ_LOG"; then echo "read the runners for a young job"; sp_teardown; return 1; fi
  # the runners cannot be read: nothing told, one warning, not twice
  _cr_waiting '["macos"]'
  out="$(STUB_FJ_RUNNERS=500 _cr 2>/dev/null)"
  assert_contains "$out" "steward: could not read its runners for widget (alpha): forge runners: Forgejo answered HTTP 500" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "goes unreported until it can be read (cel ci runners widget --workspace alpha)" || { echo "$out"; sp_teardown; return 1; }
  out="$(STUB_FJ_RUNNERS=500 _cr 2>/dev/null)"
  case "$out" in *"could not read"*) echo "said twice: $out"; sp_teardown; return 1 ;; esac
  assert_eq "$(_cr_sent | wc -l | tr -d ' ')" 0 || { _cr_sent; sp_teardown; return 1; }
  # another cause - the jobs cannot be read - is said; a good read ends it,
  # and the same failure after that is said again
  out="$(STUB_FJ_JOBS='{}' _cr 2>/dev/null)"
  assert_contains "$out" "steward: could not read its waiting CI jobs for widget (alpha): forge queued_jobs: Forgejo answered HTTP 404" || { echo "$out"; sp_teardown; return 1; }
  STUB_FJ_RUNS='[]' _cr >/dev/null 2>&1
  if grep -q '^ci-runners-read:' "$CEL_STEWARD_STATE"; then echo "a good read left the failure recorded"; sp_teardown; return 1; fi
  assert_contains "$(STUB_FJ_JOBS='{}' _cr 2>/dev/null)" "could not read its waiting CI jobs for widget" || { sp_teardown; return 1; }
  sp_teardown
}

# No runner has the labels: said so, and a scope it could not read is named
# in the warning - a runner may be there that it cannot see.
test_steward_names_a_job_no_runner_matches_and_what_it_cannot_read() {
  _cr_box || { sp_teardown; return 1; }
  _cr_waiting '["windows"]'
  STUB_FJ_RUNNERS=403 _cr >/dev/null 2>&1 || { sp_teardown; return 1; }
  local sent; sent="$(_cr_sent)"
  assert_contains "$sent" "No runner I can see has those labels - register a runner with them, or change the job's runs-on." || { echo "$sent"; sp_teardown; return 1; }
  assert_contains "$sent" "I could not read every runner list (the repo geoff/gizmo: HTTP 403: token does not have at least one of required scope(s): [read:admin]; the site forgejo.internal: HTTP 403" || { echo "$sent"; sp_teardown; return 1; }
  sp_teardown
}

# GitHub: a self-hosted job only an offline runner matches is told; a job for
# GitHub's own hosted runners (no `self-hosted`, no runner lists it) is not.
test_steward_warns_of_a_github_self_hosted_job_and_leaves_hosted_ones() {
  _cr_box || { sp_teardown; return 1; }
  jq -nc --arg a "$(_ago 7200)" '{workflow_runs: [{id: 500, created_at: $a}]}' > "$SP_FX/gh-queued.json"
  jq -nc --arg a "$(_ago 7000)" '{jobs: [
    {id: 5000, name: "mac build", status: "queued", labels: ["self-hosted", "macOS"], created_at: $a},
    {id: 5001, name: "lint", status: "queued", labels: ["ubuntu-latest"], created_at: $a}]}' > "$SP_FX/gh-jobs.json"
  _cr >/dev/null 2>&1 || { cat "$SP_FX/gh-api.log"; sp_teardown; return 1; }
  local sent; sent="$(_cr_sent)"
  assert_eq "$(printf '%s\n' "$sent" | grep -c "CI on gadget (alpha) is stuck waiting for a runner - job 'mac build' (run 500) has waited 116 minutes for a runner labelled macos, self-hosted")" 2 \
    || { echo "$sent"; sp_teardown; return 1; }
  assert_contains "$sent" "The runner that has them is offline: mac-studio" || { echo "$sent"; sp_teardown; return 1; }
  case "$sent" in *lint*|*ubuntu*) echo "warned of a GitHub-hosted job: $sent"; sp_teardown; return 1 ;; esac
  assert_eq "$(grep -vc '^api ' "$SP_FX/gh-api.log")" 0 || { cat "$SP_FX/gh-api.log"; sp_teardown; return 1; }
  if grep -E -- '(^| )(-X|--method|-f|-F|--field|--input)( |$)' "$SP_FX/gh-api.log"; then echo "a runner read wrote"; sp_teardown; return 1; fi
  sp_teardown
}
