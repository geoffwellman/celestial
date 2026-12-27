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
session_backend: rex
review: {model: widget-model, runtime: pi}
env: {NODE_OPTIONS: --max-old-space-size=4096}
services:
  - {name: gadget, health_auth: "Bearer PLANTED-HEALTH", env: {TOKEN: PLANTED-SVC}}
products:
  - {name: widget, repos: [app], lead: true}
repos:
  - {name: app, pr: required}
Y
  printf 'session_backend: herdr\nproducts:\n  - {name: widget, orchestrator: manual}\n' > "$T/alpha/workspace.local.yaml"
  printf 'GADGET_API_KEY=PLANTED-ENVLOCAL\n' > "$T/alpha/env.local"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  printf 'classifier:\n  key: PLANTED-CLASSIFIER\nbox:\n  min_available_mb: 4000\ngateway:\n  broker_port: 1\n  omp_exclude: planted-account@example.com\n' > "$CEL_CONFIG_FILE"
  export DAYTONA_API_KEY=PLANTED-DAYTONA
}
# the feed runs with none of the registry's environment overrides set: a CEL_* variable in the caller's shell must not
# change what the fixture shows (the readers below are run the same way)
_st() {
  local v
  for v in $(jq -r '.keys[] | .env // empty' "$CEL_ROOT/lib/settings-registry.json"); do unset "$v"; done
  "$CEL_ROOT/bin/cel" settings "$@"
}

test_every_key_in_the_registry_is_in_the_feed_with_its_facts() {
  _st_fixture
  local feed missing
  feed="$(_st list --json)" || return 1
  missing="$(jq -nr --argjson f "$feed" --slurpfile r "$CEL_ROOT/lib/settings-registry.json" \
    '[$r[0].keys[].k] - [$f.keys[].key] | .[]')"
  [ -z "$missing" ] || { echo "not in the feed: $missing"; return 1; }
  # every row says its scope, where it comes from, what reads it, how it changes and when it takes effect
  jq -e 'all(.keys[]; (.scope | IN("box","workspace","product","repo","pipeline")) and (.from | IN("box","ws","local","def","pipe","env","plane"))
     and (.read_by | length > 0) and (.effect | length > 0) and (.how | IN("cel","hand","screen")) and has("default") and (.restart | type == "boolean"))' <<<"$feed" >/dev/null \
    || { echo "a row lacks a fact"; return 1; }
  # the five scopes are all there
  assert_eq "$(jq -r '[.keys[].scope] | unique | join(",")' <<<"$feed")" "box,pipeline,product,repo,workspace" || return 1
}

test_values_come_from_the_file_that_holds_them() {
  _st_fixture
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "box.min_available_mb") | "\(.value) \(.from)"' <<<"$feed")" "4000 box" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "box.warn_available_mb") | "\(.value) \(.from) \(.default)"' <<<"$feed")" "null def 5120" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "policy.merge") | "\(.where) \(.value) \(.from)"' <<<"$feed")" "alpha self ws" || return 1
  # session_backend is read from workspace.yaml alone (run.sh): the overlay's herdr is not what the launch uses
  assert_eq "$(jq -r '.keys[] | select(.key == "session_backend") | "\(.value) \(.from)"' <<<"$feed")" "rex ws" || return 1
  # no layout in this fixture and no committed product mode: the resolver answers its default (a local manual is not
  # applied to a default manual), so the feed's source is def
  assert_eq "$(jq -r '.keys[] | select(.key == "products[].orchestrator") | "\(.where) \(.value // .default) \(.from)"' <<<"$feed")" "alpha/widget manual def" || return 1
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

# ---- b104 review round 2 ----

test_setting_a_key_leaves_a_same_named_key_in_a_nested_block_alone() {
  _st_fixture
  printf 'classifier:\n  key: PLANTED-CLASSIFIER\n  router:\n    key_env: ROUTER_VAR\n  key_env: OLD_VAR\n' >"$CEL_CONFIG_FILE"
  _st set classifier.key_env NEW_VAR --json | jq -e '.ok' >/dev/null || return 1
  assert_contains "$(cat "$CEL_CONFIG_FILE")" "    key_env: ROUTER_VAR" || { cat "$CEL_CONFIG_FILE"; return 1; }
  assert_contains "$(cat "$CEL_CONFIG_FILE")" "  key_env: NEW_VAR" || return 1
  ! grep -q OLD_VAR "$CEL_CONFIG_FILE" || { echo "the key was not replaced"; return 1; }
  assert_eq "$(grep -c 'key_env' "$CEL_CONFIG_FILE")" 2 || return 1
}

test_no_secret_value_is_in_any_jq_command_line() {
  _st_fixture
  mkdir -p "$T/shim"
  cat >"$T/shim/jq" <<'SH'
#!/bin/bash
for a in "$@"; do case "$a" in *PLANTED*) printf '%s\n' "$a" >>"$SHIM_LOG" ;; esac; done
exec /usr/bin/jq "$@"
SH
  chmod +x "$T/shim/jq"; : >"$T/argv.log"
  SHIM_LOG="$T/argv.log" PATH="$T/shim:$PATH" _st list --json >"$T/out.json" || return 1
  [ ! -s "$T/argv.log" ] || { echo "a secret reached a jq command line:"; cut -c1-80 "$T/argv.log"; return 1; }
  # the shim does see the planted values it is looking for: the feed itself still reads the files
  assert_eq "$(jq -r '.keys[] | select(.key == "classifier.key") | .set' "$T/out.json")" true || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "services") | .set' "$T/out.json")" true || return 1
}

test_a_value_must_be_one_its_reader_takes() {
  _st_fixture
  local c
  for c in 'talk.session_minutes 61' 'talk.session_minutes 0' 'talk.voice a/b' 'talk.voice a@b' 'talk.voice a+b' \
           "talk.voice $(printf 'x%.0s' $(seq 1 81))" "talk.model $(printf 'y%.0s' $(seq 1 81))" 'talk.model a/b'; do
    # shellcheck disable=SC2086
    _st set $c --check --json >/dev/null && { echo "accepted: ${c:0:40}"; return 1; }
  done
  for c in 'talk.session_minutes 60' 'talk.session_minutes 1' 'talk.voice Kore' 'talk.model gemini-4-live' "talk.voice $(printf 'x%.0s' $(seq 1 80))" 'checkpoint.explain_model deepseek/deepseek-v4.1-flash'; do
    # shellcheck disable=SC2086
    _st set $c --check --json >/dev/null || { echo "refused: ${c:0:40}"; return 1; }
  done
  # the registry says the same as the readers: talk.mjs takes 1..60 minutes and [A-Za-z0-9._-]{1,80}
  assert_eq "$(jq -c '[.keys[] | select(.k == "talk.session_minutes") | .min, .max]' "$CEL_ROOT/lib/settings-registry.json")" '[1,60]' || return 1
  assert_contains "$(grep -n "session_minutes, DEFAULTS.session_minutes" "$CEL_ROOT/tools/dash/talk.mjs")" "1, 60" || return 1
  assert_contains "$(grep -n "doc.voice" "$CEL_ROOT/tools/dash/talk.mjs")" "[A-Za-z0-9._-]{1,80}" || return 1
}

test_a_number_too_big_for_arithmetic_is_refused_not_wrapped() {
  _st_fixture
  local out
  out="$(_st set build.slots 18446744073709551617 --check --json)" && { echo "a wrapped number was valid: $out"; return 1; }
  assert_contains "$out" "whole number" || return 1
  _st set build.slots 1234567890 --check --json >/dev/null && { echo "10 digits accepted"; return 1; }
  _st set sandbox.monthly_ceiling_usd 99999999999999999999 --check --json >/dev/null && return 1
  _st set build.slots 4 --check --json >/dev/null || return 1
}

test_a_text_value_yaml_would_read_as_another_kind_is_refused() {
  _st_fixture
  local v before; before="$(cat "$CEL_CONFIG_FILE")"
  for v in yes No true null '~' on OFF 1e3 123 1.5 y; do
    _st set talk.voice "$v" --json >/dev/null && { echo "accepted $v"; return 1; }
  done
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || return 1
  _st set talk.voice Kore --json >/dev/null || return 1
}

test_a_pair_saved_together_is_judged_together_in_either_order() {
  _st_fixture
  # warn 5120, min 4000 now. Raising both: min 7000 alone is above warn; with warn 8000 assumed it is fine.
  _st set box.min_available_mb 7000 --check --json >/dev/null && { echo "min above warn passed alone"; return 1; }
  _st set box.min_available_mb 7000 --assume box.warn_available_mb=8000 --check --json >/dev/null || { echo "the pair was refused"; return 1; }
  _st set box.min_available_mb 7000 --assume box.warn_available_mb=8000 --json >/dev/null || return 1
  _st set box.warn_available_mb 8000 --assume box.min_available_mb=7000 --json >/dev/null || return 1
  assert_eq "$(_st list --json | jq -c '[.keys[] | select(.key == "box.min_available_mb" or .key == "box.warn_available_mb") | .value] | sort')" '[7000,8000]' || return 1
  # a pair that is wrong together is still refused
  _st set box.min_available_mb 9000 --assume box.warn_available_mb=8500 --check --json >/dev/null && { echo "a bad pair passed"; return 1; }
  _st set box.min_available_mb 7000 --assume 'x=abc' --json >/dev/null && return 1
  return 0
}

test_the_legacy_host_section_is_read_the_way_the_readers_read_it() {
  _st_fixture
  printf 'host:\n  min_available_mb: 3500\n  warn_available_mb: 3600\ngateway:\n  gateway_port: 8400\n' >"$CEL_CONFIG_FILE"
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "box.min_available_mb") | "\(.value) \(.from)"' <<<"$feed")" "3500 box" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "gateway.port") | "\(.value) \(.from)"' <<<"$feed")" "8400 box" || return 1
  # the cross rule reads host: too: warn is 3600 there, so min 3700 is above it
  _st set box.min_available_mb 3700 --check --json >/dev/null && { echo "the host: warn value was not seen"; return 1; }
  _st set gateway.door_port 8400 --check --json >/dev/null && { echo "the legacy gateway_port was not seen"; return 1; }
  # box: wins where both are set
  printf 'host:\n  min_available_mb: 3500\nbox:\n  min_available_mb: 3200\n' >"$CEL_CONFIG_FILE"
  assert_eq "$(_st list --json | jq -r '.keys[] | select(.key == "box.min_available_mb") | .value')" 3200 || return 1
}

test_pipeline_rows_read_the_pipeline_file_and_name_the_keys_it_has() {
  _st_fixture
  mkdir -p "$T/alpha/.cel/pipelines"
  cat >"$T/alpha/.cel/pipelines/widget.yaml" <<'Y'
pipeline: widget
version: 1
about: Moves a widget change to main
limits: {budget_usd: 6, active_time: 3h, back_edges: 3}
steps:
  - {id: intake}
  - {id: land}
Y
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.scope == "pipeline" and .key == "limits.active_time") | "\(.where) \(.value) \(.from)"' <<<"$feed")" "alpha/widget 3h pipe" || return 1
  assert_eq "$(jq -r '.keys[] | select(.scope == "pipeline" and .key == "limits.back_edges") | .value' <<<"$feed")" 3 || return 1
  assert_eq "$(jq -r '.keys[] | select(.scope == "pipeline" and .key == "limits.budget_usd") | .value' <<<"$feed")" 6 || return 1
  assert_eq "$(jq -r '.keys[] | select(.scope == "pipeline" and .key == "steps") | .value' <<<"$feed")" "2 set" || return 1
  assert_eq "$(jq -r '.keys[] | select(.scope == "pipeline" and .key == "about") | .value' <<<"$feed")" "Moves a widget change to main" || return 1
  # nothing reads limits.max_hours: it is not a row
  assert_eq "$(jq -r '[.keys[] | select(.key == "limits.max_hours")] | length' <<<"$feed")" 0 || return 1
  # the pipeline reads these limit keys
  grep -rq "active_time" "$CEL_ROOT/rust/crates/cel-pipeline" && grep -rq "back_edges" "$CEL_ROOT/rust/crates/cel-pipeline" || { echo "the pipeline crate does not read them"; return 1; }
  ! grep -rq "max_hours" "$CEL_ROOT/rust/crates/cel-pipeline" "$CEL_ROOT/docs/pipelines.md" || { echo "something reads max_hours"; return 1; }
}

test_the_bridge_token_and_the_gateway_key_files_are_set_or_not_set_never_their_value() {
  _st_fixture
  local bridge="${XDG_DATA_HOME:-$HOME/.local/share}/cel/decide-bridge"
  mkdir -p "$HOME/.local/share/cel/gateway" "$bridge"
  export CEL_GATEWAY_STATE="$HOME/.local/share/cel/gateway"
  printf 'PLANTED-BRIDGE\n' >"$bridge/token"
  printf 'PLANTED-GWKEY\n' >"$CEL_GATEWAY_STATE/api-key"
  local feed; feed="$(_st list --json)"
  case "$feed" in *PLANTED-BRIDGE*|*PLANTED-GWKEY*) echo "a key file's content is in the feed"; return 1;; esac
  assert_eq "$(jq -c '[.keys[] | select(.key | IN("decide-bridge/token", "gateway/api-key", "gateway/management-key")) | [.key, .set, .secret, has("value")]] | sort' <<<"$feed")" \
    '[["decide-bridge/token",true,true,false],["gateway/api-key",true,true,false],["gateway/management-key",false,true,false]]' || return 1
}

test_the_plane_defaults_are_rows_with_their_value_from_agents_yaml() {
  _st_fixture
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "defaults.thinking") | "\(.value) \(.from) \(.how)"' <<<"$feed")" "high plane hand" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "defaults.core") | .from' <<<"$feed")" plane || return 1
}

# Every key the first review named as live and missing is now a row (or the inventory says why it is not).
test_the_keys_the_review_named_are_rows() {
  _st_fixture
  local k feed; feed="$(_st list --json)"
  for k in role_profiles me layout.panes 'products[].name' 'products[].repos' 'repos[].name' 'repos[].host' 'repos[].pr_authors' 'repos[].seed' 'repos[].role_profiles' \
           pipeline version start about input output limits.budget_usd limits.active_time limits.back_edges defaults.core defaults.thinking; do
    assert_eq "$(jq -r --arg k "$k" '[.keys[] | select(.key == $k)] | length > 0' <<<"$feed")" true || { echo "no row for $k"; return 1; }
  done
}

# NOT CIRCULAR: the code's own readers decide what is live. Every `cel_config_get <section> <key>` in lib/ and
# bin/ (and every key docs/settings.md lists as live with no other home) is a row, a legacy spelling a row
# reads (its `alt`), or a name the unused list says nothing reads.
test_every_key_the_code_reads_is_a_row_or_is_named_as_legacy_or_unused() {
  _st_fixture
  local readers missing k
  readers="$(grep -rhoE 'cel_config_(get|get_json) [a-z_]+ [a-z_]+' "$CEL_ROOT/lib" "$CEL_ROOT/bin" | awk '{print $2 "." $3}' | sort -u)"
  [ "$(wc -l <<<"$readers")" -gt 15 ] || { echo "the scan found too few readers: $readers"; return 1; }
  missing=""
  for k in $readers; do
    jq -e --arg k "$k" '([.keys[] | .k, (.alt // empty)] | index($k)) != null or ([.unused[].k] | index($k)) != null' "$CEL_ROOT/lib/settings-registry.json" >/dev/null \
      || missing="$missing $k"
  done
  # cannot.do is prose in a comment, not a key
  missing="${missing// cannot.do/}"
  [ -z "${missing// /}" ] || { echo "read by the code, not in the registry:$missing"; return 1; }
  # the keys docs/settings.md lists as live with no other home
  missing=""
  for k in $(sed -n '/^## Keys with no other home/,/^## Names that do nothing/p' "$CEL_ROOT/docs/settings.md" | grep -oE '^\| `[a-z_.]+`' | tr -d '|` '); do
    jq -e --arg k "$k" '([.keys[] | .k] | index($k)) != null' "$CEL_ROOT/lib/settings-registry.json" >/dev/null || missing="$missing $k"
  done
  [ -z "${missing// /}" ] || { echo "docs/settings.md lists these as live, the registry lacks them:$missing"; return 1; }
}

# THE INVENTORY ITSELF (docs/settings-inventory.md, sections 1-5): every key it lists is a row of the registry, a
# legacy name a row reads, a name the unused list says nothing reads, or is named in `covers` - as part of a row that
# holds its whole block (profiles.*, steps[].*, services[].*) or read-only with its reason (a host file). Rust readers
# are in the inventory too, which the cel_config_get scan above cannot see.
test_every_key_in_the_inventory_sections_1_to_5_is_a_row_or_named_with_its_reason() {
  python3 - "$CEL_ROOT" <<'PY' || return 1
import json, re, sys
root = sys.argv[1]
reg = json.load(open(root + "/lib/settings-registry.json"))
norm = lambda k: k.replace("[]", "")
rows = {norm(r["k"]) for r in reg["keys"]} | {norm(r["alt"]) for r in reg["keys"] if r.get("alt")}
unused = {norm(u["k"]) for u in reg["unused"]}
covers = reg["covers"]
text = open(root + "/docs/settings-inventory.md").read()
body = text[text.index("\n## 1."):text.index("\n## 6.")]
keys = []
for line in body.splitlines():
    m = re.match(r"^\| `([^`]+)`", line)
    if m:
        keys.append(m.group(1))
assert len(keys) > 150, f"the inventory parse found only {len(keys)} keys"
missing = []
for k in keys:
    if norm(k) in rows or norm(k) in unused:
        continue
    c = covers.get(k)
    if c is None:
        missing.append(k)
    elif "row" in c and norm(c["row"]) not in rows:
        missing.append(f"{k} (covered by {c['row']}, which is not a row)")
    elif "readonly" in c and len(c["readonly"]) < 10:
        missing.append(f"{k} (read-only with no reason)")
if missing:
    print("in the inventory, not a row or named:", *missing, sep="\n  ")
    sys.exit(1)
print(len(keys), "inventory keys, all covered")
PY
}

test_the_two_keys_the_lead_named_are_rows() {
  _st_fixture
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "memory.restart") | "\(.how) \(.default)"' <<<"$feed")" "cel true" || return 1
  assert_eq "$(jq -r '[.keys[] | select(.key == "repos[].review.extra")] | length' <<<"$feed")" 1 || return 1
  _st set memory.restart false --check --json >/dev/null || return 1
  _st set memory.restart off --check --json >/dev/null && { echo "off is not a bool the setter writes"; return 1; }
  return 0
}

# ---- b104 review round 3: every value is what cel's own reader answers ----

# A REPO'S lead IS THE LEAD OF THE PRODUCT THAT IS THAT REPO (ws_product_lead): an undeclared product is its repo, and
# its lead is repos[].lead. A declared product reads its own lead, never its repo's.
test_a_repo_level_lead_reads_as_the_product_lead() {
  _st_fixture
  printf 'name: alpha\nrepos:\n  - {name: gadget, pr: required, lead: true}\n  - {name: app, pr: required}\n' > "$T/alpha/workspace.yaml"
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "products[].lead" and .where == "alpha/gadget") | "\(.value) \(.from)"' <<<"$feed")" "true ws" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "products[].lead" and .where == "alpha/app") | "\(.value) \(.from)"' <<<"$feed")" "null def" || return 1
  printf 'name: alpha\nproducts:\n  - {name: gadget, repos: [gadget]}\nrepos:\n  - {name: gadget, pr: required, lead: true}\n' > "$T/alpha/workspace.yaml"
  feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "products[].lead" and .where == "alpha/gadget") | "\(.value) \(.from)"' <<<"$feed")" "null def" || return 1
}

# A VALUE cel REFUSES SAYS SO: repos[].pr takes required or none, and any other stops the PR commands (ws_repo_pr). And a
# default cel works out for itself (here the agents' memory limit) is a default, not something the box config set.
test_a_value_cel_refuses_says_so_and_a_worked_out_default_is_a_default() {
  _st_fixture
  printf 'name: alpha\npolicy: {pr: draft}\nrepos:\n  - {name: app}\n' > "$T/alpha/workspace.yaml"
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "repos[].pr" and .where == "alpha/app") | .value' <<<"$feed")" \
    "draft (refused by cel: it must be required or none)" || return 1
  assert_eq "$(jq -r '.keys[] | select(.key == "agent_memory.max_mb") | .from' <<<"$feed")" def || return 1
  printf 'agent_memory: {max_mb: 9000}\n' >> "$CEL_CONFIG_FILE"
  feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "agent_memory.max_mb") | "\(.value) \(.from)"' <<<"$feed")" "9000 box"
}

# worker_profiles: is the spelling every workspace on this box still uses; profiles: is read beside it (yaml.sh).
test_worker_profiles_are_read_as_the_launch_profiles() {
  _st_fixture
  printf 'worker_profiles:\n  deepseek: {runtime: pi, model: deepseek/deepseek-v4-flash}\n' >> "$T/alpha/workspace.yaml"
  local feed; feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "profiles" and .where == "alpha") | "\(.value) \(.from)"' <<<"$feed")" "set ws" || return 1
  printf 'profiles:\n  astra: {runtime: pi, model: gpt-6-astra}\n' >> "$T/alpha/workspace.yaml"
  feed="$(_st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "profiles" and .where == "alpha") | "\(.value) \(.from)"' <<<"$feed")" "set ws" || return 1
}

# A DAYTONA KEY IN THE LIFECYCLE KEY FILE IS SET (cel's own check, daytona-keys.sh), and its value never reaches the feed.
test_a_daytona_key_only_in_the_key_file_is_set_and_its_value_is_never_shown() {
  _st_fixture
  unset DAYTONA_API_KEY
  local data="$T/data" feed
  mkdir -p "$data/cel/sandbox/keys"
  printf 'DAYTONA_API_KEY=PLANTED-KEYFILE\n' > "$data/cel/sandbox/keys/lifecycle.env"
  feed="$(XDG_DATA_HOME="$data" _st list --json)" || return 1
  case "$feed" in *PLANTED-KEYFILE*) echo "the key file's value reached the feed"; return 1;; esac
  assert_eq "$(jq -c '.keys[] | select(.key == "DAYTONA_API_KEY") | [.set, .from, has("value")]' <<<"$feed")" '[true,"file",false]' || return 1
  # a line that sets it to nothing is no key
  printf 'DAYTONA_API_KEY=""\n' > "$data/cel/sandbox/keys/lifecycle.env"
  feed="$(XDG_DATA_HOME="$data" _st list --json)"
  assert_eq "$(jq -r '.keys[] | select(.key == "DAYTONA_API_KEY") | .set' <<<"$feed")" false || return 1
}

# ONE FIXTURE, EVERY SPELLING: the legacy host: section beside box:, gateway_port beside port, worker_profiles beside
# profiles, a repo's lead, mode, home and prefix for an undeclared product, a product's backlog beside the workspace's, a
# committed and an overlay value for one key, env and config for one key, a key file beside the environment, a pipeline
# file, and a secret in each place a secret is kept.
_st_every_spelling() {
  cat > "$T/alpha/workspace.yaml" <<'Y'
name: alpha
policy: {merge: self}
session_backend: rex
backlog: {archive_after_days: 9, backend: file}
layout: {orchestrators: auto}
skills_off: [widget-skill]
review: {model: widget-model, runtime: pi, pool: pool-a, thinking: low}
env: {NODE_OPTIONS: --max-old-space-size=4096}
services:
  - {name: gadget, health_auth: "Bearer PLANTED-HEALTH", env: {TOKEN: PLANTED-SVC}}
worker_profiles:
  deepseek: {runtime: pi, model: deepseek/deepseek-v4-flash}
role_profiles: {orchestrator: deepseek}
products:
  - {name: widget, repos: [app], lead: true, backlog: {archive_after_days: 4}, skills_off: [gadget-skill]}
repos:
  - {name: app, pr: required, read_only: false, pr_authors: [bot-a], seed: [apps/x/.dev.vars, {path: apps/y/out, copy: true}], skills_off: [app-skill]}
  - {name: gadget, pr: none, lead: true, mode: solo, home: sam, owns_paths: [apps/y], prefix: GD, prefix_aliases: [GE]}
Y
  # The overlay sets keys cel's merge carries (role_profiles, products, repos, env, me) and keys it does not carry (policy,
  # review, kind, session_backend): a reader must answer from the merged view or from the committed file as cel does.
  cat > "$T/alpha/workspace.local.yaml" <<'Y'
session_backend: herdr
me: sam
kind: personal
policy: {pr: none, merge: humans}
review: {model: local-review}
env: {NODE_OPTIONS: local-node, LOCAL_ONLY: "1"}
role_profiles: {orchestrator: astra}
products:
  - {name: widget, orchestrator: auto, lead: false, home: sam}
  - {name: gadget, role_profiles: {solo: deepseek}}
repos:
  - {name: app, role_profiles: {solo: deepseek}, pr: none, lead: true, home: sam}
Y
  mkdir -p "$T/alpha/.cel/pipelines"
  printf 'pipeline: widget\nversion: 1\nabout: Moves a widget change\nlimits: {budget_usd: 6, active_time: 3h, back_edges: 3}\nsteps:\n  - {id: intake}\n' \
    > "$T/alpha/.cel/pipelines/widget.yaml"
  printf 'classifier:\n  key: PLANTED-CLASSIFIER\n  key_env: CLASSIFIER_VAR\n  router: {provider: openrouter, model: typesafe/jev-1.13}\nbox:\n  min_available_mb: 4000\n  warn_available_mb: 4500\nhost:\n  max_swap_pct: 70\n  psi_some_pct: 25\ngateway:\n  gateway_port: 8400\n  omp_exclude: planted-account@example.com\n  omp_include_all: true\n  pools: {main: {accounts: [a]}}\nmemory:\n  restart_mb: 3000\n  ceiling_mb: 6000\nagent_memory:\n  oom_policy: kill\n  max_mb: 2048\ntalk: {monthly_cap_usd: 25, session_minutes: 7.5, voice: Puck}\ncheckpoint: {explain_model: test/model, explain_data_collection: allow}\nupdate: {channel: main}\nserve: {ignore: "tmux,ssh"}\nsandbox: {monthly_ceiling_usd: 50, offload_provider: daytona}\ndash: {port: 7771}\n' \
    > "$CEL_CONFIG_FILE"
  mkdir -p "$T/data/cel/sandbox/keys" "$T/data/cel/decide-bridge" "$T/data/cel/gateway"
  printf 'DAYTONA_API_KEY=PLANTED-KEYFILE\n' > "$T/data/cel/sandbox/keys/lifecycle.env"
  printf 'PLANTED-BRIDGE\n' > "$T/data/cel/decide-bridge/token"
  printf 'PLANTED-GWKEY\n' > "$T/data/cel/gateway/api-key"
}

# EVERY ROW AGREES WITH ITS READER (ongoing). On the every-spelling fixture each row, at each place it is shown, is run once
# more as its registry reader names it (tests/lib/settings-reader.sh runs cel's own function and adapts its answer). The
# comparison is decided by the row's type: a secret, a list, a map, a struct or a private row compares set or not set only;
# a scalar (int, num, bool, text, enum) must match the effective value exactly, which is the feed's value, else its default.
# A row with no reader must say why in the registry (reader_reason). A reader the libraries do not define fails by name.
test_every_row_agrees_with_its_reader_on_a_fixture_with_every_spelling() {
  _st_fixture
  _st_every_spelling
  local reg="$CEL_ROOT/lib/settings-registry.json" bad
  # no tailnet address on either side: a `tailscale` that answers nothing, as on a runner with no tailnet
  mkdir -p "$T/notailnet" && printf '#!/bin/sh\nexit 1\n' > "$T/notailnet/tailscale" && chmod +x "$T/notailnet/tailscale"
  ( export PATH="$T/notailnet:$PATH" XDG_DATA_HOME="$T/data" CEL_GATEWAY_STATE="$T/data/cel/gateway"; _st list --json > "$T/feed.json" ) || return 1
  case "$(cat "$T/feed.json")" in *PLANTED*) echo "a planted value reached the feed"; return 1;; esac
  bad="$(jq -r '.keys[] | select(.reader == null and ((.reader_reason // "") == "")) | "\(.k): a row with no reader and no reason"' "$reg")"
  [ -z "$bad" ] || { printf '%s\n' "$bad"; return 1; }
  jq -r '.keys[] | [.key, .where] | @tsv' "$T/feed.json" > "$T/places.tsv"
  jq -r '.keys[] | [.k, (.reader // "-"), (.scope // "-"), (.reader_kind // "value")] | @tsv' "$reg" > "$T/readers.tsv"
  (
    export PATH="$T/notailnet:$PATH" XDG_DATA_HOME="$T/data" CEL_GATEWAY_STATE="$T/data/cel/gateway" CEL_CONFIG_FILE="$T/config.yaml"
    # a row's environment override is read by its own reader; the comparison is of the config and the files, so unset them
    local v
    for v in $(jq -r '.keys[] | .env // empty' "$reg"); do unset "$v"; done
    . "$CEL_ROOT/tests/lib/settings-reader.sh"
    _st_load_libs
    declare -A rdr=() scp=() knd=()
    while IFS=$'\t' read -r k r s n; do rdr["$k"]="$r"; scp["$k"]="$s"; knd["$k"]="$n"; done < "$T/readers.tsv"
    while IFS=$'\t' read -r key where; do
      ws="" p="" r=""
      case "${scp[$key]:-}" in
        box) ;;
        workspace) ws="$where" ;;
        product | pipeline) ws="${where%%/*}"; p="${where#*/}" ;;
        repo) ws="${where%%/*}"; r="${where#*/}" ;;
      esac
      [ -n "${rdr[$key]:-}" ] && [ "${rdr[$key]}" != - ] || continue
      answer="$(_st_read_row "${knd[$key]}" "${rdr[$key]}" "${ws:+$T/$ws}" "$p" "$r" 2>>"$T/reader-errors.txt")" || answer=""
      jq -cn --arg k "$key" --arg w "$where" --arg raw "$answer" '{key: $k, where: $w, raw: $raw}'
    done < "$T/places.tsv"
  ) > "$T/readers.jsonl"
  if [ -s "$T/reader-errors.txt" ]; then echo "readers the libraries do not define:"; sort -u "$T/reader-errors.txt"; return 1; fi
  bad="$(jq -rs --slurpfile f "$T/feed.json" --slurpfile reg "$reg" '
    ($f[0].keys | map({key: (.key + "@" + .where), value: (. + {ev: (if .value == null then .default else .value end)})}) | from_entries) as $shown
    | ($reg[0].keys | map({key: .k, value: .}) | from_entries) as $rows
    | .[] | . as $c | ($shown[$c.key + "@" + $c.where]) as $s | ($rows[$c.key] // {}) as $row
    | ($row.type // "") as $t
    | if $s == null then "\($c.key) @ \($c.where): the reader answers, the feed has no row here"
      elif $t == "map" then
        # a map shows its names: compare the reader names (JSON keys, or one name a line) with the feed names
        ((if ($c.raw | startswith("{")) then ($c.raw | fromjson | keys) else ($c.raw | split("\n") | map(select(. != ""))) end) | sort) as $want
        | ((if $s.ev == null then [] else ($s.ev | tostring | split(", ")) end) | sort) as $got
        | (if $want == $got then empty
           else "\($c.key) @ \($c.where): the reader names [\($want | join(", "))], the feed shows [\($got | join(", "))]" end)
      elif ($row.reader_kind // "") == "names" then
        # a list the reader names one a line: the feed joins the same names, in the same order
        ((($c.raw | split("\n")) | map(select(. != ""))) | join(", ")) as $want
        | (if ($s.ev | type) == "string" then $s.ev else "" end) as $got
        | (if $want == $got then empty
           else "\($c.key) @ \($c.where): the reader names [\($want)], the feed shows [\($got)]" end)
      elif ($row.secret // false) or ($row.private // false) or ($t | IN("list", "struct")) then
        (if ((if $s | has("set") then $s.set else $s.ev != null end) == (($c.raw == "" or $c.raw == "[]" or $c.raw == "{}" or $c.raw == "null") | not)) then empty
         else "\($c.key) @ \($c.where): the reader says set=\(($c.raw == "" or $c.raw == "[]" or $c.raw == "{}" or $c.raw == "null") | not), the feed says set=\(if $s | has("set") then $s.set else $s.ev != null end)" end)
      elif ($c.raw == "" or $c.raw == "[]" or $c.raw == "{}" or $c.raw == "null") then
        (if $s.ev == $row.def then empty else "\($c.key) @ \($c.where): the reader answers nothing, the feed shows \($s.ev | tostring), default \($row.def | tostring)" end)
      elif ($row.validated == true) and ($row.opts != null) and ($c.raw != "") and ($c.raw | startswith("INVALID:") | not) and (($row.opts | index([$c.raw])) == null) then
        # cel refuses a value outside the registry opts, as ws_repo_pr does: the feed shows it with the refusal
        (if $s.ev == "\($c.raw) (refused by cel: it must be \($row.opts | join(" or ")))" then empty
         else "\($c.key) @ \($c.where): cel refuses \($c.raw), the feed shows \($s.ev | tostring)" end)
      elif ($c.raw | startswith("INVALID:")) then
        (if $s.ev == (($c.raw | ltrimstr("INVALID:")) + " (refused by cel: it must be \($row.opts | join(" or ")))") then empty
         else "\($c.key) @ \($c.where): the reader refuses \($c.raw | ltrimstr("INVALID:")), the feed shows \($s.ev | tostring)" end)
      elif $t | IN("int", "num") then
        (if (try ($c.raw | tonumber) catch "x") == $s.ev then empty
         else "\($c.key) @ \($c.where): the reader says \($c.raw), the feed shows \($s.ev | tostring)" end)
      elif $t == "bool" then
        (if $s.ev == ($c.raw == "true") then empty
         else "\($c.key) @ \($c.where): the reader says \($c.raw), the feed shows \($s.ev | tostring)" end)
      elif $t | IN("text", "enum", "string") then
        (if $s.ev == $c.raw then empty
         else "\($c.key) @ \($c.where): the reader says \($c.raw | .[0:60]), the feed shows \($s.ev | tostring | .[0:60])" end)
      else "\($c.key) @ \($c.where): the row has no type the test knows (\($t))" end' "$T/readers.jsonl")"
  [ -z "$bad" ] || { printf 'rows that disagree with their reader:\n%s\n' "$bad"; return 1; }
}

# EVERY DEFAULT IS APPLIED WHERE ITS ROW SAYS (ongoing). A row's default is the value the screen shows when nothing is set,
# so it must be the value the code applies. Each row with a default names the source that applies it: default_in gives
# the file and a piece of its text (the line that applies the fallback). The test asserts that text is in that file, and
# that the default (default_literal where the code writes another word for it, such as off for a read-only false) is a
# whole word in it. A row whose code writes no word for its default carries default_waiver, with the reason.
test_each_default_is_applied_where_its_default_says() {
  local reg="$CEL_ROOT/lib/settings-registry.json" row key din file text literal path bad=""
  while IFS= read -r row; do
    key="$(jq -r '.k' <<<"$row")"
    din="$(jq -c '.default_in // null' <<<"$row")"
    if [ "$din" = null ]; then
      [ -n "$(jq -r '.default_waiver // ""' <<<"$row")" ] || bad+="$key: default has no default_in and no default_waiver"$'\n'
      continue
    fi
    file="$(jq -r '.file' <<<"$din")"; text="$(jq -r '.text' <<<"$din")"; path="$CEL_ROOT/$file"
    [ -f "$path" ] || { bad+="$key: default_in file $file is missing"$'\n'; continue; }
    grep -qF -- "$text" "$path" || { bad+="$key: default_in text is not in $file"$'\n'; continue; }
    literal="$(jq -r '.default_literal // (.def | tostring)' <<<"$row")"
    printf '%s\n' "$text" | grep -qwF -- "$literal" || bad+="$key: default_in text does not show the default $literal"$'\n'
  done <<<"$(jq -c '.keys[] | select(.def != null)' "$reg")"
  [ -z "$bad" ] || { printf 'defaults not applied where their row says:\n%s' "$bad"; return 1; }
}

# AN ENVIRONMENT OVERRIDE IS THE VALUE ITS READER TAKES (ongoing). The box, budget and fleet readers take a CEL_* variable
# before the file: a number there wins, anything else that is set gives the default (the file is not read), and an empty
# variable is no answer. The feed must show the same value, and say the variable set it. The readers run here with the
# variables set, so the test proves the feed and the reader agree on an override, not only on the file.
test_an_environment_override_is_the_value_its_reader_takes() {
  _st_fixture
  _st_every_spelling
  mkdir -p "$T/notailnet" && printf '#!/bin/sh\nexit 1\n' > "$T/notailnet/tailscale" && chmod +x "$T/notailnet/tailscale"
  ( export PATH="$T/notailnet:$PATH" XDG_DATA_HOME="$T/data" CEL_GATEWAY_STATE="$T/data/cel/gateway" CEL_BUILD_SLOTS=7 CEL_BUDGET_MAX_LIVE_AGENTS=junk CEL_BOX_MAX_SWAP_PCT=55; "$CEL_ROOT/bin/cel" settings list --json > "$T/feed-env.json" ) || return 1
  local got want reader
  got="$(jq -c '[.keys[] | select(.key == "build.slots" or .key == "budget.max_live_agents" or .key == "box.max_swap_pct") | [.key, .value, .from]] | sort' "$T/feed-env.json")"
  want='[["box.max_swap_pct",55,"env"],["budget.max_live_agents",null,"def"],["build.slots",7,"env"]]'
  [ "$(jq -cS . <<<"$got")" = "$(jq -cS . <<<"$want")" ] || { printf 'the feed shows %s, want %s\n' "$got" "$want"; return 1; }
  reader="$(
    export CEL_BUILD_SLOTS=7 CEL_BUDGET_MAX_LIVE_AGENTS=junk CEL_BOX_MAX_SWAP_PCT=55 XDG_DATA_HOME="$T/data" CEL_CONFIG_FILE="$T/config.yaml"
    sed "1,2d" "$CEL_ROOT/tests/lib/settings-reader.sh" > "$T/reader-fns.sh"; . "$T/reader-fns.sh"; _st_load_libs
    printf '%s|%s|%s' "$(_st_read_row value boxguard_build_slots '' '' '')" "$(_st_read_row value budget_max_live_agents '' '' '')" \
      "$(_st_read_row value boxguard_max_swap_pct '' '' '')"
  )"
  [ "$reader" = "7|8|55" ] || { printf 'the readers give %s, want 7|8|55\n' "$reader"; return 1; }
}

# THE FEED'S CHILD PROCESSES ARE BOUNDED (ongoing). Every external program the list runs is a PATH shim that logs its name
# and arguments and then runs the real program, so the count is what the feed spawns, not what it times. The bound is a
# ratchet on the fixture: main's program runs about 95 children here; the bound is that plus 10 per cent.
test_the_feed_runs_at_most_the_bounded_number_of_children_on_the_fixture() {
  _st_fixture
  _st_every_spelling
  local shims="$T/shims" log="$T/children.log" orig="$PATH" name real n
  mkdir -p "$shims"; : > "$log"
  for name in jq git md5sum cksum cut basename grep sed awk tail head mktemp mv mkdir rm cat tr timeout uname readlink sort wc chmod ls; do
    real="$(PATH="$orig" command -v "$name" 2>/dev/null)" || continue
    {
      printf '#!/bin/bash\n'
      printf 'printf "%%s\\n" "%s" >> "%s"\n' "$name" "$log"
      printf 'exec "%s" "$@"\n' "$real"
    } > "$shims/$name"
    chmod +x "$shims/$name"
  done
  ( export XDG_DATA_HOME="$T/data" CEL_GATEWAY_STATE="$T/data/cel/gateway" PATH="$shims:$orig"
  _st list --json > "$T/feed.json" ) || return 1
  n="$(wc -l < "$log")"
  [ "$n" -le 105 ] || { echo "the list ran $n children on the fixture (bound 105: main's program plus 10 per cent)"; return 1; }
}

test_an_update_channel_cel_does_not_know_shows_as_release() {
  _st_fixture
  local v got
  for v in main release nightly; do
    printf 'update: {channel: %s}\n' "$v" > "$CEL_CONFIG_FILE"
    got="$(_st list --json | jq -r '.keys[] | select(.key == "update.channel") | "\(.value) \(.from)"')"
    assert_eq "$got" "$([ "$v" = main ] && echo main || echo release) box" || return 1
  done
}

# A settings file whose cache entry a gc pass removes between the entry's path being given out and its read:
# the reader makes the entry again and the value is the file's. The reader used to read the path it was given,
# find nothing and answer {} - which the Settings screen would show, and a save would write over.
test_settings_json_of_reads_the_file_when_gc_removes_its_entry_in_the_window() {
  local T got
  T="$(mktemp -d)"
  printf 'name: demo\nthings: 3\n' >"$T/config.yaml"
  got="$(SETT_T="$T" CEL_YAML_CACHE="$T/yaml-json" /bin/bash -c '
    source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/yaml.sh"; source "$CEL_ROOT/lib/settings.sh"
    eval "$(declare -f _yaml_json | sed "1s/^_yaml_json/_yaml_json_real/")"
    _yaml_json() {
      local p; p="$(_yaml_json_real "$@")" || return 1
      if [ ! -e "$SETT_T/removed-once" ]; then : >"$SETT_T/removed-once"; rm -f -- "$p"; fi
      _YAML_JSON_PATH="$p"   # as _yaml_json leaves it
      printf "%s" "$p"
    }
    _settings_json_of "$SETT_T/config.yaml"' 2>&1)"
  [ -e "$T/removed-once" ] || { echo "the window was never reached: $got"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -c . <<<"$got" 2>/dev/null)" '{"name":"demo","things":3}' || { echo "got: $got"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
