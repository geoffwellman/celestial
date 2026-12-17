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
