# shellcheck shell=bash
# cel settings (lib/settings.sh, lib/settings-registry.json): the Settings
# screen's read and its owner-only setter, run through bin/cel on a temp HOME
# with one workspace (a product, a repo, an overlay, an env.local) and a box
# config. Nothing from the live box is read or written.
source "$CEL_ROOT/tests/lib/assert.sh"

_st_fixture() {
  T="$(mktemp -d)"
  trap 'rm -rf "$T"' EXIT
  export HOME="$T/home"; mkdir -p "$HOME/.local/share/cel" "$T/alpha"
  export CEL_REGISTRY="$T/registry.yaml" CEL_MANIFEST="$CEL_ROOT/agents.yaml" CEL_MANIFEST_CACHE="$T/cache"
  export CEL_DECIDE_TTY=1 CEL_CONFIG_FILE="$T/config.yaml"   # a person at a terminal, as cel decide's tests
  cat > "$T/alpha/workspace.yaml" <<'Y'
name: alpha
policy: {merge: self}
review: {model: widget-model, runtime: pi}
env: {NODE_OPTIONS: --max-old-space-size=4096}
services:
  - {name: gadget, health_auth: "Bearer PLANTED-HEALTH", env: {TOKEN: PLANTED-SVC}}
products:
  - {name: widget, repos: [app], lead: true}
repos:
  - {name: app, pr: required}
Y
  printf 'session_backend: rex\nproducts:\n  - {name: widget, orchestrator: manual}\n' > "$T/alpha/workspace.local.yaml"
  printf 'GADGET_API_KEY=PLANTED-ENVLOCAL\n' > "$T/alpha/env.local"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'classifier:\n  key: PLANTED-CLASSIFIER\nbox:\n  min_available_mb: 4000\ngateway:\n  broker_port: 1\n  omp_exclude: planted-account@example.com\n' > "$CEL_CONFIG_FILE"
  export DAYTONA_API_KEY=PLANTED-DAYTONA
}
_st() { "$CEL_ROOT/bin/cel" settings "$@"; }

test_every_key_in_the_registry_is_in_the_feed_with_its_facts() {
  _st_fixture
  local feed missing
  feed="$(_st list --json)" || return 1
  missing="$(jq -nr --argjson f "$feed" --slurpfile r "$CEL_ROOT/lib/settings-registry.json" \
    '[$r[0].keys[].k] - [$f.keys[].key] | .[]')"
  [ -z "$missing" ] || { echo "not in the feed: $missing"; return 1; }
  # every row says its scope, where it comes from, what reads it, how it changes and when it takes effect
  jq -e 'all(.keys[]; (.scope | IN("box","workspace","product","repo","pipeline")) and (.from | IN("box","ws","local","def","pipe","env"))
     and (.read_by | length > 0) and (.effect | length > 0) and (.how | IN("cel","hand","screen")) and has("default") and (.restart | type == "boolean"))' <<<"$feed" >/dev/null \
    || { echo "a row lacks a fact"; return 1; }
  # the five scopes are all there
  assert_eq "$(jq -r '[.keys[].scope] | unique | join(",")' <<<"$feed")" "box,pipeline,product,repo,workspace" || return 1
}

test_values_come_from_the_file_that_holds_them() {
  _st_fixture
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "box.min_available_mb") | "\(.value) \(.from)"' <<<"$feed")" "4000 box" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "box.warn_available_mb") | "\(.value) \(.from)"' <<<"$feed")" "null def" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "policy.merge") | "\(.where) \(.value) \(.from)"' <<<"$feed")" "alpha self ws" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "session_backend") | "\(.value) \(.from)"' <<<"$feed")" "rex local" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "products[].orchestrator") | "\(.where) \(.value) \(.from)"' <<<"$feed")" "alpha/widget manual local" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "products[].lead") | "\(.value) \(.from)"' <<<"$feed")" "true ws" || return 1
  # an env block shows its names, never its values
  assert_eq "$(jq -r '.keys[] | select(.key == "env") | .value' <<<"$feed")" "NODE_OPTIONS" || return 1
}

test_the_feed_carries_no_secret_value() {
  _st_fixture
  local feed; feed="$(_st list --json)"
  case "$feed" in *PLANTED*|*planted-account*) echo "a planted secret reached the feed:"; printf '%s\n' "$feed" | grep -o 'PLANTED[A-Z-]*\|planted-account[^"]*' | sort -u; return 1;; esac
  assert_eq "$(jq -r '.keys[] | select(.key == "classifier.key") | "\(.set) \(has("value"))"' <<<"$feed")" "true false" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "env.local") | "\(.set)"' <<<"$feed")" "true" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "services") | "\(.set)"' <<<"$feed")" "true" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "DAYTONA_API_KEY") | "\(.set)"' <<<"$feed")" "true" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "gateway.omp_exclude") | .value' <<<"$feed")" "set" || return 1
  # and the text listing too
  case "$(_st list)" in *PLANTED*) echo "a secret in the text listing"; return 1;; esac
  # unset: not set
  printf 'box:\n  min_available_mb: 4000\n' > "$CEL_CONFIG_FILE"; unset DAYTONA_API_KEY
  assert_eq "$(_st list --json | jq -r '.keys[] | select(.key == "classifier.key") | .set')" "false" || return 1
}

test_a_valid_value_is_checked_then_written() {
  _st_fixture
  local before; before="$(cat "$CEL_CONFIG_FILE")"
  _st set box.min_available_mb 4500 --check --json | jq -e '.ok == true and .checked == true' >/dev/null || return 1
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { echo "--check wrote"; return 1; }
  _st set box.min_available_mb 4500 --json | jq -e '.ok == true and .value == "4500"' >/dev/null || return 1
  assert_eq "$(_st list --json | jq -r '.keys[] | select(.key == "box.min_available_mb") | .value')" "4500" || return 1
  grep -q 'PLANTED-CLASSIFIER' "$CEL_CONFIG_FILE" || { echo "another key was lost"; return 1; }
  _st set update.channel main --json | jq -e '.ok' >/dev/null || return 1
  assert_eq "$(_st list --json | jq -r '.keys[] | select(.key == "update.channel") | "\(.value) \(.from)"')" "main box" || return 1
}

test_an_invalid_value_is_refused_in_cels_words_and_nothing_is_written() {
  _st_fixture
  local before out; before="$(cat "$CEL_CONFIG_FILE")"
  for c in 'box.min_available_mb abc' 'box.min_available_mb 12' 'box.max_swap_pct 101' 'update.channel nightly' \
           'gateway.omp_include_all yes' 'sandbox.monthly_ceiling_usd -5' 'box.min_available_mb 6000' \
           'gateway.door_port 8317' 'talk.voice a;b' 'no.such_key 1'; do
    # shellcheck disable=SC2086
    out="$(_st set $c --json)" && { echo "accepted: $c"; return 1; }
    jq -e '.ok == false and (.message | contains("nothing written"))' <<<"$out" >/dev/null || { echo "no cel words for: $c: $out"; return 1; }
    assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { echo "wrote on: $c"; return 1; }
  done
  assert_contains "$(_st set box.max_swap_pct 101 --json)" "must be from 1 to 100 %" || return 1
}

test_a_key_with_no_setter_is_refused_and_names_the_file() {
  _st_fixture
  local out before; before="$(cat "$CEL_CONFIG_FILE")"
  out="$(_st set policy.merge people --json)" && return 1
  assert_contains "$out" "edit it by hand in workspace.yaml" || return 1
  out="$(_st set gateway.pools x --json)" && return 1
  assert_contains "$out" "its own screen (/accounts)" || return 1
  out="$(_st set classifier.key sk-x --json)" && return 1
  assert_contains "$out" "a secret" || return 1
  case "$out" in *sk-x*) echo "a refused secret was echoed"; return 1;; esac
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || return 1
  # the feed says the same: how, and the file
  local row; row="$(_st list --json | jq -c '.keys[] | select(.key == "policy.merge")')"
  assert_eq "$(jq -r '"\(.how) \(.edit_file)"' <<<"$row")" "hand workspace.yaml" || return 1
  assert_eq "$(_st list --json | jq -r '.keys[] | select(.key == "gateway.pools") | "\(.how) \(.screen)"')" "screen /accounts" || return 1
}

test_an_agent_is_refused_and_nothing_is_written() {
  _st_fixture
  local before out role; before="$(cat "$CEL_CONFIG_FILE")"
  for role in solo orchestrator lead reviewer; do
    out="$(CEL_ROLE=$role _st set box.min_available_mb 4500 --json)" && { echo "$role was allowed"; return 1; }
    assert_contains "$out" "an agent does not change settings" || return 1
  done
  out="$(CEL_PRODUCT=widget _st set box.min_available_mb 4500 --json)" && { echo "a shed role was allowed"; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || return 1
  # the reads and --check stay open
  CEL_ROLE=solo _st list --json >/dev/null || return 1
  CEL_ROLE=solo _st set box.min_available_mb 4500 --check --json >/dev/null || return 1
}

test_unused_keys_in_live_files_are_listed() {
  _st_fixture
  local u; u="$(_st unused --json)"
  assert_eq "$(jq -r 'map(.key) | sort | join(",")' <<<"$u")" "gateway.broker_port,review.runtime" || return 1
  assert_eq "$(jq -r '.[] | select(.key == "review.runtime") | .in' <<<"$u")" "alpha workspace.yaml" || return 1
  assert_eq "$(_st list --json | jq -c .unused)" "$u" || return 1
}
