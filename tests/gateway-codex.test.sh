# shellcheck shell=bash
# Codex through the box gateway is a first-class transport, and a native-start
# omp still gets the gateway registered.
#
# Codex models ride `openai-responses` (CLIProxyAPI serves POST /v1/responses,
# the /v1/responses/compact route, and the Responses websocket upgrade on the
# same path; omp and pi speak `openai-responses`) under exactly the id the
# gateway publishes. These tests pin what the WRITERS and the ROUTER produce;
# the wire is proven separately, with a real authenticated turn, never here
# (no key, no network, no inference).
source "$CEL_ROOT/tests/lib/gateway-codex-fixture.sh"

# ---------------------------------------------------------------- pi writer

test_pi_codex_models_use_the_responses_api_not_chat_completions() {
  _gwc_setup
  gateway_pi_models_write "$T/pi/models.json" || { _gwc_teardown; return 1; }
  local f="$T/pi/models.json"
  assert_eq "$(jq -r '.providers["ompgw-codex"].api' "$f")" openai-responses
  assert_eq "$(jq -r '.providers["ompgw-codex"].baseUrl' "$f")" "http://127.0.0.1:8317/v1"
  assert_eq "$(jq -r '.providers["ompgw-codex"].headers["x-session-id"]' "$f")" '$CEL_SESSION_ID'
  assert_eq "$(jq -r '.providers["ompgw-codex"].apiKey' "$f")" '$OMP_GATEWAY_TOKEN'
  # The chat-completions block is no longer where a Codex id lives.
  assert_eq "$(jq -r '[.providers.ompgw.models[]? | .id] | map(select(test("gpt|codex"))) | length' "$f")" 0
  _gwc_teardown
}

test_pi_codex_catalog_discovers_versioned_ids_and_leaves_claude_alone() {
  _gwc_setup
  gateway_pi_models_write "$T/pi/models.json" || { _gwc_teardown; return 1; }
  local f="$T/pi/models.json"
  assert_eq "$(jq -r '[.providers["ompgw-codex"].models[].id] | sort | join(",")' "$f")" \
    "codex-mini-latest,gpt-5.5,gpt-5.5-codex,gpt-5.6-2026-10-01"
  assert_eq "$(jq -r '[.providers["ompgw-claude"].models[].id] | join(",")' "$f")" "claude-sonnet-4-6"
  assert_eq "$(jq -r '.providers["ompgw-claude"].api' "$f")" anthropic-messages
  # omp-scoped ids stay out of pi entirely
  ! grep -q 'omp/' "$f" || { echo "omp-scoped id leaked into pi"; _gwc_teardown; return 1; }
  _gwc_teardown
}

# Exact catalog entries supply capability metadata; an id without its own
# entry is never registered, and never lent another model's capabilities.
test_pi_codex_metadata_is_only_what_the_catalog_states() {
  _gwc_setup
  gateway_pi_models_write "$T/pi/models.json" || { _gwc_teardown; return 1; }
  local f="$T/pi/models.json" m
  m='.providers["ompgw-codex"].models[]'
  assert_eq "$(jq -r "$m | select(.id==\"gpt-5.5\") | .contextWindow" "$f")" 272000
  assert_eq "$(jq -r "$m | select(.id==\"gpt-5.5\") | .reasoning" "$f")" true
  assert_eq "$(jq -r "$m | select(.id==\"gpt-5.5\") | .thinkingLevelMap | keys | join(\",\")" "$f")" "high,low,medium"
  assert_eq "$(jq -r "$m | select(.id==\"gpt-5.6-2026-10-01\") | .reasoning" "$f")" false
  assert_eq "$(jq -r "$m | select(.id==\"gpt-5.6-2026-10-01\") | has(\"thinkingLevelMap\")" "$f")" false
  assert_eq "$(jq -r "$m | select(.id==\"gpt-5.6-2026-10-01\") | .contextWindow" "$f")" 1000000
  _gwc_teardown
}

test_pi_codex_uses_exact_published_native_capabilities_without_family_guesses() {
  _gwc_setup
  export CEL_PI_CODEX_CATALOG_FILE="$T/pi-catalog.json"
  cat > "$CEL_PI_CODEX_CATALOG_FILE" <<'EOS'
[{"id":"gpt-6.1-sol","name":"Sol 6.1","api":"openai-responses","contextWindow":500000,"maxTokens":128000,"input":["text","image"],"reasoning":true,"thinkingLevelMap":{"off":null,"minimal":"low","low":"low","medium":"medium","high":"high","xhigh":"xhigh","max":"max"},"compat":{"supportsMidConvoSystemMessages":true}}]
EOS
  gateway_models_json_existing() { printf '%s' '{"data":[{"id":"gpt-6.1-sol"},{"id":"gpt-6.1-sol-unpublished"}]}'; }
  gateway_pi_models_write "$T/pi/models.json" || { _gwc_teardown; return 1; }
  local f="$T/pi/models.json" m='.providers["ompgw-codex"].models[]'
  assert_eq "$(jq -c "$m | select(.id==\"gpt-6.1-sol\") | [.contextWindow,.maxTokens,.input,.reasoning,.thinkingLevelMap.medium,.thinkingLevelMap.off,.compat.supportsMidConvoSystemMessages]" "$f")" '[500000,128000,["text","image"],true,"medium",null,true]'
  assert_eq "$(jq -c '[.providers[].models[] | select(.id=="gpt-6.1-sol-unpublished")] | length' "$f")" 0
  unset CEL_PI_CODEX_CATALOG_FILE
  _gwc_teardown
}

test_pi_codex_write_keeps_the_owners_providers_and_never_writes_the_key() {
  _gwc_setup
  printf '{"providers":{"mine":{"baseUrl":"https://example.invalid/v1","models":[{"id":"m1"}]}}}' >"$T/pi/models.json"
  gateway_pi_models_write "$T/pi/models.json" || { _gwc_teardown; return 1; }
  assert_eq "$(jq -r '.providers.mine.baseUrl' "$T/pi/models.json")" "https://example.invalid/v1"
  ! grep -q "fixture-key" "$T/pi/models.json" || { echo "api key written"; _gwc_teardown; return 1; }
  _gwc_teardown
}

test_pi_provider_helper_names_the_codex_family() {
  local id
  for id in gpt-5.5 gpt-5.5-codex gpt-5.6-2026-10-01 codex-mini-latest o4-mini openai-codex/gpt-5.5 ompgw/codex/gpt-5.5; do
    assert_eq "$(gateway_pi_provider_for_model "$id")" ompgw-codex || { echo "id: $id"; return 1; }
  done
  assert_eq "$(gateway_pi_provider_for_model claude-sonnet-4-6)" ompgw-claude
  assert_eq "$(gateway_pi_provider_for_model deepseek-v4)" ompgw
}

# ---------------------------------------------------------------- omp writer

test_omp_models_register_codex_on_the_responses_api_beside_claude() {
  _gwc_setup
  gateway_omp_models_write "$T/omp/models.yml" "$T/catalog.json" || { _gwc_teardown; return 1; }
  local f="$T/omp/models.yml"
  assert_eq "$(yq -r '.providers["celgw-codex"].api' "$f")" openai-responses
  assert_eq "$(yq -r '.providers["celgw-codex"].baseUrl' "$f")" "http://127.0.0.1:8317/v1"
  assert_eq "$(yq -r '.providers["celgw-codex"].apiKey' "$f")" OMP_GATEWAY_TOKEN
  assert_eq "$(yq -r '.providers["celgw-codex"].headers["x-session-id"]' "$f")" CEL_SESSION_ID
  assert_eq "$(yq -r '[.providers["celgw-codex"].models[].id] | sort | join(",")' "$f")" \
    "codex-mini-latest,gpt-5.5,gpt-5.5-codex,gpt-5.6-2026-10-01"
  assert_eq "$(yq -r '.providers.celgw.api' "$f")" anthropic-messages
  assert_eq "$(yq -r '[.providers.celgw.models[].id] | join(",")' "$f")" "omp/claude-sonnet-4-6"
  ! grep -q "fixture-key" "$f" || { echo "api key written"; _gwc_teardown; return 1; }
  _gwc_teardown
}

# A gateway with only Codex published (no Claude pool yet) still registers Codex;
# the writer fails only when it has NOTHING to register.
test_omp_models_register_codex_when_no_claude_model_is_published() {
  _gwc_setup
  GWC_MODELS='{"data":[{"id":"gpt-5.5"}]}'
  printf '#!/usr/bin/env bash\ncase "$1" in ready) exit 0;; models) printf %%s '"'"'%s'"'"';; esac\n' "$GWC_MODELS" >"$T/gwstub"
  gateway_omp_models_write "$T/omp/models.yml" "$T/catalog.json" || { _gwc_teardown; return 1; }
  assert_eq "$(yq -r '[.providers["celgw-codex"].models[].id] | join(",")' "$T/omp/models.yml")" gpt-5.5
  assert_eq "$(yq -r '.providers | has("celgw")' "$T/omp/models.yml")" false
  printf '#!/usr/bin/env bash\ncase "$1" in ready) exit 0;; models) printf %%s '"'"'{"data":[{"id":"mistral-x"}]}'"'"';; esac\n' >"$T/gwstub"
  assert_fails gateway_omp_models_write "$T/omp/models2.yml" "$T/catalog.json"
  _gwc_teardown
}

test_omp_models_write_keeps_unrelated_providers() {
  _gwc_setup
  printf 'providers:\n  mine:\n    baseUrl: https://example.invalid\n    apiKey: MINE\n' >"$T/omp/models.yml"
  gateway_omp_models_write "$T/omp/models.yml" "$T/catalog.json" || { _gwc_teardown; return 1; }
  assert_eq "$(yq -r '.providers.mine.apiKey' "$T/omp/models.yml")" MINE
  _gwc_teardown
}

# A stand-in for omp 19.4.11's `models --json`, as the evidence measured it (b223):
# an effort outside STUB_OMP_ACCEPTS (default: the six it accepts) makes it warn
# that models.yml failed validation on stderr, exit 0 and list no celgw entry;
# otherwise it lists each celgw and celgw-codex id. Its version: STUB_OMP_VERSION.
_gwc_stub_omp() { # <dir> -> <dir>/omp
  mkdir -p "$1"
  cat >"$1/omp" <<'EOS'
#!/bin/sh
if [ "$1" = --version ]; then echo "omp/${STUB_OMP_VERSION:-19.4.11}"; exit 0; fi
[ "$1" = models ] && [ "$2" = --json ] || exit 2
# STUB_OMP_LOCK: log whether that lock file is free while this check runs (a writer
# holding it blocks this probe). STUB_OMP_TOUCH: once, replace that file with
# STUB_OMP_TOUCH_SRC, as a concurrent writer would during the check.
if [ -n "${STUB_OMP_LOCK:-}" ]; then
  if flock -n "$STUB_OMP_LOCK" true; then echo free >>"$STUB_OMP_LOG"; else echo held >>"$STUB_OMP_LOG"; fi
fi
if [ -n "${STUB_OMP_TOUCH:-}" ] && [ ! -e "$STUB_OMP_TOUCH_MARK" ]; then : >"$STUB_OMP_TOUCH_MARK"; cp "$STUB_OMP_TOUCH_SRC" "$STUB_OMP_TOUCH"; fi
# STUB_OMP_SLEEP: the check takes that many seconds, as a slow omp would, and writes
# the time it ended (epoch seconds) to STUB_OMP_DONE
if [ -n "${STUB_OMP_SLEEP:-}" ]; then sleep "$STUB_OMP_SLEEP"; date +%s >"$STUB_OMP_DONE"; fi
json="$(yq -c . "$PI_CODING_AGENT_DIR/models.yml" 2>/dev/null)" || json='{}'
accepts="${STUB_OMP_ACCEPTS:-minimal low medium high xhigh max}"
bad="$(printf '%s' "$json" | jq -r --arg a "$accepts" '[(.providers // {})[] | (.models // [])[] | (.thinking.efforts // [])[]] | map(select(. as $e | ($a | split(" ") | index($e)) | not)) | .[0] // empty')"
if [ -n "$bad" ]; then
  echo "Warning: models.yml validation failed - custom providers disabled" >&2
  echo "Schema error: providers.celgw-codex.models.0.thinking.efforts: must be one of $accepts (was \"$bad\")" >&2
  echo '{"models":[]}'
  exit 0
fi
printf '%s' "$json" | jq -c '{models: [(.providers // {}) | to_entries[] | select(.key == "celgw" or .key == "celgw-codex") | .key as $p | (.value.models // [])[] | {provider: $p, kind: "chat", id: .id}]}'
EOS
  chmod +x "$1/omp"
}

# A process table with one live omp (pid 4242) whose exe is the stand-in in <dir>.
_gwc_proc_omp() { # <dir>
  mkdir -p "$T/proc/4242"; ln -sfn "$1/omp" "$T/proc/4242/exe"; export CEL_PROC_ROOT="$T/proc"
}

# omp 19.8.6's catalog carries `persistent` (Codex lists it, with an effortMap
# naming its wire value). omp 19.4.11 turns off every custom provider for it. The
# writer drops the effort and its effortMap key, the file reads clean on 19.4.11,
# and the refresh says which ids lost one.
test_omp_writer_drops_a_thinking_effort_omp_cannot_read_and_the_file_it_writes_loads() {
  _gwc_setup
  _gwc_stub_omp "$T/stub"; _gwc_proc_omp "$T/stub"
  cat >"$T/catalog-persistent.json" <<'EOS'
[{"id":"claude-sonnet-4-6","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],"contextWindow":1000000,"maxTokens":128000,
  "thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high","persistent"]}}]
EOS
  cat >"$CEL_OMP_CODEX_CATALOG_FILE" <<'EOS'
[{"id":"gpt-5.5","name":"GPT fixture","reasoning":true,"input":["text","image"],"contextWindow":272000,"maxTokens":128000,"thinking":{"mode":"effort","efforts":["low","medium","high","persistent"],"effortMap":{"persistent":"disabled"}}},
 {"id":"gpt-5.5-codex","name":"Codex fixture","reasoning":true,"input":["text","image"],"contextWindow":400000,"maxTokens":128000,"thinking":{"mode":"effort","efforts":["medium"]}},
 {"id":"gpt-5.6-2026-10-01","name":"Versioned fixture","reasoning":false,"input":["text","image"],"contextWindow":1000000,"maxTokens":128000},
 {"id":"codex-mini-latest","name":"Mini fixture","reasoning":true,"input":["text"],"contextWindow":200000,"maxTokens":100000,"thinking":{"mode":"effort","efforts":["low","high"]}}]
EOS
  local f="$T/omp/models.yml" out rc=0
  out="$(GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$f" "$T/catalog-persistent.json" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _gwc_teardown; unset CEL_PROC_ROOT; return 1; }
  assert_eq "$(grep -c persistent "$f" || true)" 0
  assert_eq "$(yq -r '.providers.celgw.models[0].thinking.efforts | join(",")' "$f")" "low,medium,high"
  assert_eq "$(yq -r '.providers["celgw-codex"].models[0].thinking | has("effortMap")' "$f")" false
  assert_contains "$out" "celgw/omp/claude-sonnet-4-6 persistent"
  assert_contains "$out" "celgw-codex/gpt-5.5 persistent"
  PI_CODING_AGENT_DIR="$T/omp" "$T/stub/omp" models --json >"$T/reader.json" 2>"$T/reader.err"
  assert_eq "$?" 0
  assert_eq "$(grep -c 'validation failed' "$T/reader.err" || true)" 0
  assert_eq "$(jq -r '[.models[] | select(.provider == "celgw")] | length' "$T/reader.json")" 1
  unset CEL_PROC_ROOT
  _gwc_teardown
}

# A running omp that refuses the candidate keeps the file byte for byte, names
# its version and the error, and leaves no temporary file. When it reads the same
# candidate, the publish goes through.
test_omp_writer_keeps_the_old_models_yml_when_a_running_omp_refuses_the_candidate() {
  _gwc_setup
  _gwc_stub_omp "$T/stub"; _gwc_proc_omp "$T/stub"
  local f="$T/omp/models.yml" out rc=0
  gateway_omp_models_write "$f" "$T/catalog.json" >/dev/null 2>&1 || { echo "first write failed"; _gwc_teardown; unset CEL_PROC_ROOT; return 1; }
  cp "$f" "$T/old-models.yml"
  cat >"$T/catalog-xhigh.json" <<'EOS'
[{"id":"claude-sonnet-4-6","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],"contextWindow":1000000,"maxTokens":128000,
  "thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high","xhigh"]}}]
EOS
  export STUB_OMP_ACCEPTS='minimal low medium high'
  out="$(GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$f" "$T/catalog-xhigh.json" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { unset STUB_OMP_ACCEPTS; _gwc_teardown; unset CEL_PROC_ROOT; return 1; }
  cmp -s "$f" "$T/old-models.yml" || { echo "the old models.yml was replaced"; unset STUB_OMP_ACCEPTS; _gwc_teardown; unset CEL_PROC_ROOT; return 1; }
  assert_contains "$out" "omp 19.4.11 (pid 4242) warned that models.yml failed validation"
  assert_contains "$out" "the file stays as it was"
  assert_eq "$(ls -A "$T/omp" | grep -c '^\.models' || true)" 0
  export STUB_OMP_ACCEPTS='minimal low medium high xhigh max'
  GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$f" "$T/catalog-xhigh.json" >/dev/null 2>&1
  assert_eq "$?" 0
  assert_eq "$(yq -r '.providers.celgw.models[0].thinking.efforts | join(",")' "$f")" "low,medium,high,xhigh"
  unset STUB_OMP_ACCEPTS CEL_PROC_ROOT
  _gwc_teardown
}

# With no omp running only the allow-list stands: a process whose exe is not omp
# is never asked, so a stand-in that would refuse the candidate (named node here)
# does not block the publish. An empty process table publishes the same way.
test_omp_writer_publishes_on_the_allow_list_alone_when_no_omp_runs() {
  _gwc_setup
  _gwc_stub_omp "$T/stub"; cp "$T/stub/omp" "$T/stub/node"
  mkdir -p "$T/proc/4243"; ln -sfn "$T/stub/node" "$T/proc/4243/exe"; export CEL_PROC_ROOT="$T/proc"
  export STUB_OMP_ACCEPTS='minimal low medium high'
  cat >"$T/catalog-xhigh.json" <<'EOS'
[{"id":"claude-sonnet-4-6","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],"contextWindow":1000000,"maxTokens":128000,
  "thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high","xhigh"]}}]
EOS
  gateway_omp_models_write "$T/omp/models.yml" "$T/catalog-xhigh.json" >/dev/null 2>&1
  assert_eq "$?" 0 || { unset STUB_OMP_ACCEPTS CEL_PROC_ROOT; _gwc_teardown; return 1; }
  assert_eq "$(yq -r '.providers.celgw.models[0].thinking.efforts | join(",")' "$T/omp/models.yml")" "low,medium,high,xhigh"
  rm -rf "$T/proc"; mkdir -p "$T/proc"
  gateway_omp_models_write "$T/omp/models2.yml" "$T/catalog-xhigh.json" >/dev/null 2>&1
  assert_eq "$?" 0
  unset STUB_OMP_ACCEPTS CEL_PROC_ROOT
  _gwc_teardown
}

# The check runs with no file lock held: another launch's write must not wait for it
# (b223 follow-up). The stand-in probes the lock while it runs.
test_omp_check_runs_with_no_lock_held_so_another_writer_is_not_blocked() {
  _gwc_setup
  _gwc_stub_omp "$T/stub"; _gwc_proc_omp "$T/stub"
  local f="$T/omp/models.yml"
  gateway_omp_models_write "$f" "$T/catalog.json" >/dev/null 2>&1 || { echo "first write failed"; _gwc_teardown; unset CEL_PROC_ROOT; return 1; }
  cat >"$T/catalog-xhigh.json" <<'EOS'
[{"id":"claude-sonnet-4-6","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],"contextWindow":1000000,"maxTokens":128000,
  "thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high","xhigh"]}}]
EOS
  export STUB_OMP_LOCK="$f.lock" STUB_OMP_LOG="$T/lockstate"; : >"$STUB_OMP_LOG"
  rc=0; out="$(GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$f" "$T/catalog-xhigh.json" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] || { echo "second write refused: $out"; unset STUB_OMP_LOCK STUB_OMP_LOG CEL_PROC_ROOT; _gwc_teardown; return 1; }
  assert_eq "$(cat "$STUB_OMP_LOG")" free
  unset STUB_OMP_LOCK STUB_OMP_LOG CEL_PROC_ROOT
  _gwc_teardown
}

# A write that lands while the candidate is checked is merged, not overwritten: the
# candidate is built again from the file as it now is and checked again (b223
# follow-up). Here another writer adds an owner's provider during the first check.
test_omp_publish_merges_a_write_that_lands_while_the_candidate_is_checked() {
  _gwc_setup
  _gwc_stub_omp "$T/stub"; _gwc_proc_omp "$T/stub"
  local f="$T/omp/models.yml"
  gateway_omp_models_write "$f" "$T/catalog.json" >/dev/null 2>&1 || { echo "first write failed"; _gwc_teardown; unset CEL_PROC_ROOT; return 1; }
  cat >"$T/catalog-xhigh.json" <<'EOS'
[{"id":"claude-sonnet-4-6","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],"contextWindow":1000000,"maxTokens":128000,
  "thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high","xhigh"]}}]
EOS
  jq -n '{baseUrl: "https://example.invalid/v1", apiKey: "MINE", models: []}' >"$T/mine.json"
  yq -y --slurpfile m "$T/mine.json" '.providers.mine = $m[0]' "$f" >"$T/other2.yml"
  export STUB_OMP_TOUCH="$f" STUB_OMP_TOUCH_SRC="$T/other2.yml" STUB_OMP_TOUCH_MARK="$T/touched"
  rc=0; out="$(GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$f" "$T/catalog-xhigh.json" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] || { echo "write refused: $out"; unset STUB_OMP_TOUCH STUB_OMP_TOUCH_SRC STUB_OMP_TOUCH_MARK CEL_PROC_ROOT; _gwc_teardown; return 1; }
  assert_eq "$([ -e "$T/touched" ] && echo touched)" touched
  assert_eq "$(yq -r '.providers.mine.apiKey' "$f")" MINE
  assert_eq "$(yq -r '.providers.celgw.models[0].thinking.efforts | join(",")' "$f")" "low,medium,high,xhigh"
  unset STUB_OMP_TOUCH STUB_OMP_TOUCH_SRC STUB_OMP_TOUCH_MARK CEL_PROC_ROOT
  _gwc_teardown
}

# The published file is stamped when it replaces the old one, not when it was built:
# a load failure omp logs during the check must read as older than the fixed file, or
# the steward would keep naming an agent that has since read a good file (b223 follow-up).
test_omp_publish_stamps_the_file_at_the_rename_not_at_the_build() {
  _gwc_setup
  _gwc_stub_omp "$T/stub"; _gwc_proc_omp "$T/stub"
  local f="$T/omp/models.yml"
  gateway_omp_models_write "$f" "$T/catalog.json" >/dev/null 2>&1 || { echo "first write failed"; _gwc_teardown; unset CEL_PROC_ROOT; return 1; }
  cat >"$T/catalog-xhigh.json" <<'EOS'
[{"id":"claude-sonnet-4-6","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],"contextWindow":1000000,"maxTokens":128000,
  "thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high","xhigh"]}}]
EOS
  export STUB_OMP_SLEEP=2 STUB_OMP_DONE="$T/check-done"
  rc=0; out="$(GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$f" "$T/catalog-xhigh.json" 2>&1)" || rc=$?
  unset STUB_OMP_SLEEP STUB_OMP_DONE CEL_PROC_ROOT
  [ "$rc" -eq 0 ] || { echo "write refused: $out"; _gwc_teardown; return 1; }
  [ -s "$T/check-done" ] || { echo "no omp check ran"; _gwc_teardown; return 1; }
  # the file was built 2 s before its check ended; it must carry a time from after that
  [ "$(stat -c %Y "$f")" -ge "$(cat "$T/check-done")" ] || { echo "file stamped $(( $(cat "$T/check-done") - $(stat -c %Y "$f") )) s before its check ended"; _gwc_teardown; return 1; }
  _gwc_teardown
}

# ---------------------------------------------------------------- the router

_gwc_profile() { # <runtime> <model> -> resolves a gateway profile in $T
  cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/workspace.yaml"
  cat >>"$T/workspace.yaml" <<YAML
worker_profiles:
  p: { runtime: $1, model: $2, via: gateway, thinking: high }
YAML
  mkdir -p "$T/repos/widget"
  PROFILE_VETO="" PROFILE_NOTE="" PROFILE_MODEL=""
  profile_resolve "$T" p >/dev/null 2>&1
}

test_profile_pi_codex_resolves_to_the_responses_provider_with_a_model_pi_can_load() {
  _gwc_setup
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO PROFILE_VIA PROFILE_GATEWAY_ACCOUNTS
  local m
  for m in codex/gpt-5.5 openai-codex/gpt-5.5 gpt-5.5 ompgw/codex/gpt-5.5; do
    _gwc_profile pi "$m"
    assert_eq "$PROFILE_MODEL" "ompgw-codex/gpt-5.5" || { echo "model: $m"; _gwc_teardown; return 1; }
    assert_eq "$PROFILE_VETO" ""
  done
  assert_eq "$PROFILE_GATEWAY_ACCOUNTS" 1
  # the launch id is exactly <provider>/<id> as models.json writes them
  gateway_pi_models_write "$T/pi/models.json"
  jq -e '.providers["ompgw-codex"].models[] | select(.id == "gpt-5.5")' "$T/pi/models.json" >/dev/null \
    || { echo "profile model not in models.json"; _gwc_teardown; return 1; }
  _gwc_teardown
}

test_profile_omp_codex_is_accepted_and_resolves_to_celgw_codex() {
  _gwc_setup
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO PROFILE_VIA PROFILE_GATEWAY_ACCOUNTS
  _gwc_profile omp openai-codex/gpt-5.5-codex
  assert_eq "$PROFILE_VETO" "" || { _gwc_teardown; return 1; }
  assert_eq "$PROFILE_MODEL" "celgw-codex/gpt-5.5-codex"
  assert_eq "$PROFILE_THINKING" high
  assert_contains "$PROFILE_NOTE" "via gateway"
  _gwc_teardown
}

# no substitution: an id the gateway does not publish is a veto BY NAME, and a
# vault with no Codex account is a veto, never "use whatever is there".
test_profile_codex_is_vetoed_by_name_when_unpublished_or_without_an_account() {
  _gwc_setup
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO PROFILE_VIA PROFILE_GATEWAY_ACCOUNTS rt
  for rt in pi omp; do
    _gwc_profile "$rt" gpt-9.9-unpublished
    assert_contains "$PROFILE_VETO" "gpt-9.9-unpublished" || { echo "rt: $rt"; _gwc_teardown; return 1; }
  done
  rm -f "$T"/state/auth/codex-*.json
  for rt in pi omp; do
    _gwc_profile "$rt" gpt-5.5
    assert_contains "$PROFILE_VETO" "cel gateway login codex" || { echo "rt: $rt"; _gwc_teardown; return 1; }
  done
  _gwc_teardown
}

# The Claude path is unchanged for both runtimes.
test_profile_claude_routing_is_unchanged_by_the_codex_support() {
  _gwc_setup
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO PROFILE_VIA PROFILE_GATEWAY_ACCOUNTS
  _gwc_profile pi claude-sonnet-4-6
  assert_eq "$PROFILE_MODEL" "ompgw-claude/claude-sonnet-4-6"
  _gwc_profile omp anthropic/claude-sonnet-4-6
  assert_eq "$PROFILE_MODEL" "celgw/omp/claude-sonnet-4-6"
  _gwc_teardown
}

# ------------------------------------------ native start, gateway later

test_native_omp_start_registers_the_gateway_provider_beside_the_launch_env() {
  _gwc_setup
  local -a GATEWAY_ENV=(); local PROFILE_VIA=""
  # omp's own catalog is not on this box: the seam is the catalog file.
  export CEL_OMP_CATALOG_FILE="$T/catalog.json"
  _run_profile_gateway_setup omp omp-worker 0 1 sess-1 || { _gwc_teardown; return 1; }
  assert_eq "${#GATEWAY_ENV[@]}" 2
  assert_eq "$(yq -r '.providers | has("celgw-codex")' "$T/omp/models.yml")" true
  assert_eq "$(yq -r '.providers | has("celgw")' "$T/omp/models.yml")" true
  unset CEL_OMP_CATALOG_FILE
  _gwc_teardown
}

# Direct-only boxes keep working: no gateway configured => no env, no file, no error.
test_native_omp_start_on_a_direct_only_box_registers_nothing_and_succeeds() {
  _gwc_setup
  : >"$CEL_CONFIG_FILE"; rm -f "$T/state/api-key"
  local -a GATEWAY_ENV=(stale); local PROFILE_VIA=""
  _run_profile_gateway_setup omp omp-worker 0 1 || { echo "direct-only launch failed"; _gwc_teardown; return 1; }
  assert_eq "${#GATEWAY_ENV[@]}" 0
  [ ! -e "$T/omp/models.yml" ] || { echo "models.yml written without a gateway"; _gwc_teardown; return 1; }
  _gwc_teardown
}

# A configured gateway that is merely down must not strand a native start; the
# registration is skipped with a warning and the env is still given.
test_native_omp_start_survives_a_down_gateway_with_a_warning() {
  _gwc_setup
  export GW_STUB_DOWN=1
  local -a GATEWAY_ENV=(); local PROFILE_VIA="" out
  out="$(_run_profile_gateway_setup omp omp-worker 0 1 2>&1)" || { echo "native start refused: $out"; unset GW_STUB_DOWN; _gwc_teardown; return 1; }
  assert_contains "$out" "gateway"
  [ ! -e "$T/omp/models.yml" ] || { echo "wrote models.yml from a dead gateway"; unset GW_STUB_DOWN; _gwc_teardown; return 1; }
  unset GW_STUB_DOWN
  _gwc_teardown
}

# REQUIRED gateway fails closed: no registration => the launch is refused.
test_required_gateway_launch_fails_closed_when_registration_fails() {
  _gwc_setup
  printf '#!/usr/bin/env bash\ncase "$1" in ready) exit 0;; models) printf %%s '"'"'{"data":[{"id":"mistral-x"}]}'"'"';; esac\n' >"$T/gwstub"
  local PROFILE_VIA=gateway
  export CEL_OMP_CATALOG_FILE="$T/catalog.json"
  ( _run_profile_gateway_setup omp omp-worker 1 1 ) >/dev/null 2>&1 \
    && { echo "required gateway launched with nothing registered"; _gwc_teardown; return 1; }
  unset CEL_OMP_CATALOG_FILE
  _gwc_teardown
}

# Exclusion/account scope is untouched by native registration: the native-start
# path never calls the prefix applier and never reads or writes a credential.
test_native_registration_never_touches_the_vault_or_prefixes() {
  _gwc_setup
  local before; before="$(find "$T/state/auth" -type f -exec sha256sum {} + | sort)"
  local -a GATEWAY_ENV=(); local PROFILE_VIA=""
  export CEL_OMP_CATALOG_FILE="$T/catalog.json"
  gateway_omp_scope_apply() { echo "prefix apply called" >&2; return 1; }
  _run_profile_gateway_setup omp omp-worker 0 1 >/dev/null 2>&1
  unset CEL_OMP_CATALOG_FILE
  assert_eq "$(find "$T/state/auth" -type f -exec sha256sum {} + | sort)" "$before"
  _gwc_teardown
}

# ------------------------------------------------ F2: omp writer is non-destructive
test_omp_launch_write_never_rewrites_existing_entries_or_deletes_unpublished_ids() {
  _gwc_setup
  local f="$T/omp/models.yml"
  gateway_omp_models_write "$f" "$T/catalog.json" || { _gwc_teardown; return 1; }
  # owner-tuned entry, a retired id, an unrelated provider
  yq -y '.providers["celgw-codex"].models |= map(if .id == "gpt-5.5" then .contextWindow = 555 else . end)
         | .providers["celgw-codex"].models += [{"id":"gpt-retired-1","contextWindow":7}]
         | .providers.mine = {"baseUrl":"https://example.invalid","apiKey":"MINE"}' "$f" >"$T/x" && mv "$T/x" "$f"
  local stamp; stamp="$(stat -c %i%Y "$f")"; sleep 1.1
  gateway_omp_models_write "$f" "$T/catalog.json" || { _gwc_teardown; return 1; }
  assert_eq "$(yq -r '.providers["celgw-codex"].models[] | select(.id=="gpt-5.5") | .contextWindow' "$f")" 555
  assert_eq "$(yq -r '[.providers["celgw-codex"].models[].id] | index("gpt-retired-1") != null' "$f")" true
  assert_eq "$(yq -r '.providers.mine.apiKey' "$f")" MINE
  assert_eq "$(stat -c %i%Y "$f")" "$stamp"       # an unchanged publish touches nothing
  # an explicit refresh lets the catalog win, still deleting nothing
  GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$f" "$T/catalog.json"
  assert_eq "$(yq -r '.providers["celgw-codex"].models[] | select(.id=="gpt-5.5") | .contextWindow' "$f")" 272000
  assert_eq "$(yq -r '[.providers["celgw-codex"].models[].id] | index("gpt-retired-1") != null' "$f")" true
  _gwc_teardown
}

# ------------------------------------------------ F3: concurrent publication
# N parallel launch-writers (each publishing one unique id) plus a refresh, pi
# AND omp: no lost update, and the symlink and file mode of an existing file are
# kept.
test_concurrent_pi_and_omp_publication_loses_no_update_and_keeps_link_and_mode() {
  _gwc_setup
  mkdir -p "$T/real"
  printf '{"providers":{}}' >"$T/real/models.json"; chmod 640 "$T/real/models.json"
  rm -f "$T/pi/models.json"; ln -s "$T/real/models.json" "$T/pi/models.json"
  printf 'providers: {}\n' >"$T/real/models.yml"; chmod 640 "$T/real/models.yml"
  ln -s "$T/real/models.yml" "$T/omp/models.yml"
  cat >"$T/gwstub-n" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '{"data":[{"id":"claude-w%s"},{"id":"omp/claude-w%s"},{"id":"gpt-w%s"}]}' "$GWC_N" "$GWC_N" "$GWC_N" ;;
esac
EOS
  chmod +x "$T/gwstub-n"; export CEL_GATEWAY_STUB="$T/gwstub-n"
  local n pids=""
  jq -n '[range(1;8) | {id:("claude-w\(.)"),name:"Claude",reasoning:true,input:["text"],contextWindow:1000000,maxTokens:128000,thinking:{mode:"anthropic-adaptive",efforts:["medium"]}}]' >"$T/cat6.json"
  jq -n '[range(1;8) | {id:("gpt-w\(.)"),name:"GPT",reasoning:true,input:["text"],contextWindow:500000,maxTokens:128000,thinking:{mode:"effort",efforts:["medium"]}}]' >"$CEL_OMP_CODEX_CATALOG_FILE"
  jq -n '[range(1;8) | tostring as $n |
    {id:("claude-w"+$n),api:"anthropic-messages",name:("Claude "+$n),contextWindow:1000000,maxTokens:128000,reasoning:true,input:["text","image"]},
    {id:("gpt-w"+$n),api:"openai-responses",name:("GPT "+$n),contextWindow:500000,maxTokens:128000,reasoning:true,input:["text","image"]}]' >"$CEL_PI_CODEX_CATALOG_FILE"
  for n in 1 2 3 4 5 6; do
    ( export GWC_N=$n; gateway_pi_models_write "$T/pi/models.json"; gateway_omp_models_write "$T/omp/models.yml" "$T/cat6.json" ) &
    pids="$pids $!"
  done
  ( export GWC_N=7; GATEWAY_PI_WRITE=refresh gateway_pi_models_write "$T/pi/models.json"; GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$T/omp/models.yml" "$T/cat6.json" ) &
  pids="$pids $!"
  local p rc=0; for p in $pids; do wait "$p" || rc=1; done
  assert_eq "$rc" 0
  for n in 1 2 3 4 5 6 7; do
    jq -e --arg id "claude-w$n" '[.providers["ompgw-claude"].models[].id] | index($id) != null' "$T/real/models.json" >/dev/null \
      || { echo "pi lost claude-w$n"; _gwc_teardown; return 1; }
    jq -e --arg id "gpt-w$n" '[.providers["ompgw-codex"].models[].id] | index($id) != null' "$T/real/models.json" >/dev/null \
      || { echo "pi lost gpt-w$n"; _gwc_teardown; return 1; }
    yq -e --arg id "gpt-w$n" '[.providers["celgw-codex"].models[].id] | index($id) != null' "$T/real/models.yml" >/dev/null \
      || { echo "omp lost gpt-w$n"; _gwc_teardown; return 1; }
  done
  [ -L "$T/pi/models.json" ] && [ -L "$T/omp/models.yml" ] || { echo "a symlink was replaced by a regular file"; _gwc_teardown; return 1; }
  assert_eq "$(stat -c %a "$T/real/models.json")" 640
  assert_eq "$(stat -c %a "$T/real/models.yml")" 640
  jq -e . "$T/real/models.json" >/dev/null || { echo "torn models.json"; _gwc_teardown; return 1; }
  unset CEL_GATEWAY_STUB
  _gwc_teardown
}

# F2/review: PROVIDER-level fields an owner or repair set (headers, compat, extra
# keys) survive a launch in BOTH files; a refresh lets the plane values win.
test_launch_write_keeps_owner_provider_fields_and_refresh_restores_them() {
  _gwc_setup
  gateway_pi_models_write "$T/pi/models.json"; gateway_omp_models_write "$T/omp/models.yml" "$T/catalog.json"
  jq '.providers["ompgw-codex"].headers["x-extra"] = "owner" | .providers["ompgw-codex"].compat = {"k":1} | .providers["ompgw-codex"].baseUrl = "http://owner.invalid/v1"' "$T/pi/models.json" >"$T/x" && mv "$T/x" "$T/pi/models.json"
  yq -y '.providers["celgw-codex"].headers["x-extra"] = "owner" | .providers["celgw-codex"].compat = {"k":1}' "$T/omp/models.yml" >"$T/x" && mv "$T/x" "$T/omp/models.yml"
  gateway_pi_models_write "$T/pi/models.json"; gateway_omp_models_write "$T/omp/models.yml" "$T/catalog.json"
  assert_eq "$(jq -r '.providers["ompgw-codex"].headers["x-extra"]' "$T/pi/models.json")" owner
  assert_eq "$(jq -r '.providers["ompgw-codex"].compat.k' "$T/pi/models.json")" 1
  assert_eq "$(jq -r '.providers["ompgw-codex"].baseUrl' "$T/pi/models.json")" "http://owner.invalid/v1"
  assert_eq "$(yq -r '.providers["celgw-codex"].headers["x-extra"]' "$T/omp/models.yml")" owner
  assert_eq "$(yq -r '.providers["celgw-codex"].compat.k' "$T/omp/models.yml")" 1
  GATEWAY_PI_WRITE=refresh gateway_pi_models_write "$T/pi/models.json"
  assert_eq "$(jq -r '.providers["ompgw-codex"].baseUrl' "$T/pi/models.json")" "http://127.0.0.1:8317/v1"
  assert_eq "$(jq -r '.providers["ompgw-codex"].compat.k' "$T/pi/models.json")" 1   # refresh never deletes unknown keys
  _gwc_teardown
}


# review contract: the plane owns name/baseUrl/apiKey/api and the x-session-id
# header; every other provider key and every other header survives launch AND
# refresh; x-session-id is present even when an owner header block lacks it.
test_provider_contract_keeps_foreign_keys_and_always_carries_the_session_header() {
  _gwc_setup
  gateway_pi_models_write "$T/pi/models.json"; gateway_omp_models_write "$T/omp/models.yml" "$T/catalog.json"
  jq '.providers["ompgw-codex"].headers = {"x-owner":"1"} | .providers["ompgw-codex"].extraKey = {"deep":{"n":2}}' "$T/pi/models.json" >"$T/x" && mv "$T/x" "$T/pi/models.json"
  yq -y '.providers["celgw-codex"].headers = {"x-owner":"1"} | .providers["celgw-codex"].extraKey = {"deep":{"n":2}}' "$T/omp/models.yml" >"$T/x" && mv "$T/x" "$T/omp/models.yml"
  local mode
  for mode in launch refresh; do
    GATEWAY_PI_WRITE=$mode gateway_pi_models_write "$T/pi/models.json"; GATEWAY_PI_WRITE=$mode gateway_omp_models_write "$T/omp/models.yml" "$T/catalog.json"
    assert_eq "$(jq -r '.providers["ompgw-codex"].headers["x-owner"]' "$T/pi/models.json")" 1 || { echo "pi $mode"; return 1; }
    assert_eq "$(jq -r '.providers["ompgw-codex"].headers["x-session-id"]' "$T/pi/models.json")" '$CEL_SESSION_ID' || { echo "pi $mode"; return 1; }
    assert_eq "$(jq -r '.providers["ompgw-codex"].extraKey.deep.n' "$T/pi/models.json")" 2 || { echo "pi $mode"; return 1; }
    assert_eq "$(yq -r '.providers["celgw-codex"].headers["x-owner"]' "$T/omp/models.yml")" 1 || { echo "omp $mode"; return 1; }
    assert_eq "$(yq -r '.providers["celgw-codex"].headers["x-session-id"]' "$T/omp/models.yml")" CEL_SESSION_ID || { echo "omp $mode"; return 1; }
    assert_eq "$(yq -r '.providers["celgw-codex"].extraKey.deep.n' "$T/omp/models.yml")" 2 || { echo "omp $mode"; return 1; }
  done
  _gwc_teardown
}
