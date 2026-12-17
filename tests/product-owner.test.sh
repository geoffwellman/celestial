# shellcheck shell=bash
# ONE RULE FOR WHICH PRODUCT OWNS A REPO (lib/workspace.sh ws_product_of_repo), for every caller.
# tests/fixtures/ws-product-owner: product `bundle` lists widget and gadget, and an undeclared repo
# is ALSO named `bundle`; product `gizmo` lists no repos, and the repo `gizmo` is its own.
# The Rust gc and steward ask this same bash function, so the rule has one home.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/lib/checkpoint.sh"
PO="$CEL_ROOT/tests/fixtures/ws-product-owner"

_po_ws() {
  T="$(mktemp -d)"
  cp "$PO/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/bundle" "$T/repos/gizmo"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"; registry_add demo "$T" ""
  mkdir -p "$CEL_INBOX_DIR"
  CEL_STEWARD_STATE="$T/state" _STEWARD_STATE="$T/state"
  : > "$T/mail"
  cmd_inbox() { case "$1" in send) printf '%s\n' "$*" >> "$T/mail" ;; esac; return 0; }   # mail is recorded, never sent
}

test_the_rule_a_listed_repo_a_bare_product_and_a_clashing_name() {
  assert_eq "$(ws_product_of_repo "$PO" widget)" "bundle"
  assert_eq "$(ws_product_of_repo "$PO" gadget)" "bundle"
  # a product that lists no repos owns only the repo of its name
  assert_eq "$(ws_product_of_repo "$PO" gizmo)" "gizmo"
  # an undeclared repo named like a product that lists other repos belongs to no product
  assert_eq "$(ws_product_of_repo "$PO" bundle)" ""
}

test_product_names_are_listed_once_each() {
  assert_eq "$(ws_product_names "$PO")" "$(printf 'bundle\ngizmo')"
}

test_mail_routing_sends_a_clashing_repos_findings_to_no_products_agent() {
  assert_eq "$(ws_repo_pr_owner "$PO" bundle)" "root"
  assert_eq "$(ws_repo_pr_owner "$PO" bundle some-starter)" "some-starter"
  assert_eq "$(ws_repo_pr_owner "$PO" widget)" "bundle-orch"
  assert_eq "$(ws_repo_pr_owner "$PO" gizmo)" "gizmo-orch"
  assert_eq "$(_run_repo_product "$PO" bundle)" ""
  assert_eq "$(_run_repo_product "$PO" gizmo)" "gizmo"
  local b; b="$(CEL_ROLE='' CEL_INBOX_ME='' _run_reviewer_solo_brief "$PO" bundle 7)"
  case "$b" in *'bundle-orch'*) echo "the brief names bundle-orch"; return 1 ;; esac
  assert_contains "$b" 'send findings and your verdict to `root`'
  # plain words, never an empty code span
  assert_contains "$b" "No product owns bundle"
  case "$b" in *'``'*|*'`-orch`'*) echo "an empty product in the brief: $b"; return 1 ;; esac
}

test_doctor_says_a_repo_in_no_product_cannot_have_a_lane() {
  source "$CEL_ROOT/lib/doctor.sh"
  _po_ws
  yq -y '(.repos[] | select(.name == "bundle")).lane = "ui"' "$T/workspace.yaml" > "$T/w" && mv "$T/w" "$T/workspace.yaml"
  local out; out="$(doctor_repo_lane_lines "$T" demo)"
  assert_contains "$out" "demo/bundle: repos[].lane 'ui' is ignored: bundle belongs to no product" || { echo "$out"; rm -rf "$T"; return 1; }
  case "$out" in *"32 characters"*|*"-orch"*) echo "the product-less line: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}

test_release_names_the_repo_when_it_belongs_to_no_product() {
  source "$CEL_ROOT/lib/release.sh"
  _po_ws
  yq -y '(.repos[] | select(.name == "bundle")).release = {workflow: "release.yml", input: "version", accepts: "semver"}' "$T/workspace.yaml" > "$T/w" && mv "$T/w" "$T/workspace.yaml"
  local out rc=0; out="$(_release_only_product "$T" 1.2.3 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "bundle belongs to no product" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rex_regroup_puts_a_clashing_repos_reviewer_in_no_product() {
  source "$CEL_ROOT/lib/rex.sh"
  assert_eq "$(_regroup_product "$PO" bundle-pr-7-review reviewer bundle "" "" "")" ""
  assert_eq "$(_regroup_product "$PO" widget-pr-7-review reviewer widget "" "" "")" "bundle"
}

test_the_steward_nudges_root_for_a_clashing_repo() {
  _po_ws
  _steward_pr_nudge "$T" demo bundle 7 aaaaaaaaaaaa '{}' key1 "bundle#7 is ready" >/dev/null 2>&1
  case "$(cat "$T/mail")" in *"send bundle-orch"*) echo "mailed bundle-orch"; cat "$T/mail"; rm -rf "$T"; return 1 ;; esac
  assert_contains "$(cat "$T/mail")" "send root" || { cat "$T/mail"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_checkpoint_records_nothing_for_a_repo_in_no_product() {
  _po_ws
  assert_fails checkpoint_record_timeout "$T" bundle 7 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa land 10
  [ ! -e "$T/.cel/checkpoint/bundle.jsonl" ] || { echo "wrote a record under the clashing name"; rm -rf "$T"; return 1; }
  checkpoint_record_timeout "$T" widget 7 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa land 10 || { rm -rf "$T"; return 1; }
  [ -s "$T/.cel/checkpoint/bundle.jsonl" ] || { echo "no record for widget"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
