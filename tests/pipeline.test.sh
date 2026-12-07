# shellcheck shell=bash
# THE PIPELINE FILE, FROM OUTSIDE (docs/pipelines.md): the real runtime's
# `cel pipeline validate`, run through bin/cel as a user runs it, on YAML read
# by lib/yaml.sh. The example is taken from docs/pipelines.md itself, so the
# example the page shows is the one proven valid. Each refusal is one edit to
# that example. (The rules one by one, on the JSON form, are the cargo tests
# in rust/crates/cel-pipeline/tests/check.rs.)
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# A workspace whose product is celestial, with the page's example as its
# pipeline -> T (the workspace), F (the file); removed when the test ends.
_pl_ws() {
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  trap 'rm -rf "$T"' EXIT
  printf 'name: demo\nrepos:\n  - name: celestial\n' >"$T/workspace.yaml"
  mkdir -p "$T/.cel/pipelines"
  F="$T/.cel/pipelines/celestial.yaml"
  awk '/^```yaml$/ && !seen { seen = 1; on = 1; next } on && /^```$/ { exit } on' \
    "$CEL_ROOT/docs/pipelines.md" >"$F"
  grep -qx 'pipeline: celestial' "$F" || { echo "the example was not found in docs/pipelines.md"; return 1; }
}
_pl() { (cd "$T" && "$CEL_ROOT/bin/cel" pipeline validate "$@"); }
_pl_refused() { # <needle...> - validate exits 1, saying each needle
  local out rc=0 n
  out="$(_pl celestial 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { printf '%s\n' "$out" >&2; return 1; }
  for n in "$@"; do assert_contains "$out" "$n" || return 1; done
}

test_pipeline_the_documented_example_is_valid() {
  _pl_ws || return 1
  local out rc=0
  out="$(_pl celestial 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out" >&2; return 1; }
  assert_contains "$out" "celestial.yaml: valid - 6 steps (intake > implement > review > qa > checkpoint > land), 1 recurring job"
}

test_pipeline_validate_refuses_an_unknown_key() {
  _pl_ws || return 1
  sed -i 's/^    run: cel pr land {pr}$/&\n    colour: blue/' "$F"
  _pl_refused 'steps.land.colour: unknown key "colour"'
}

test_pipeline_validate_refuses_an_unknown_step_kind() {
  _pl_ws || return 1
  sed -i 's/^    kind: script$/    kind: shell/' "$F"
  _pl_refused 'steps.land.kind: "shell" is not a step kind: a step is agent'
}

test_pipeline_validate_refuses_a_handover_type_mismatch_between_consecutive_steps() {
  _pl_ws || return 1
  sed -i '/^  - id: review$/,/^  - id: qa$/ s/^      head: sha$/      head: text/' "$F"
  _pl_refused 'steps.review.takes.head: review takes head as text, but implement (the step before it) returns it as sha'
}

test_pipeline_validate_refuses_a_back_edge_with_no_limit() {
  _pl_ws || return 1
  sed -i '/^  back_edges: 3$/d; /^    max_rounds: 3$/d' "$F"
  _pl_refused 'steps.review.next[0]: goes back to implement with no limit'
}

test_pipeline_validate_refuses_a_missing_run_budget() {
  _pl_ws || return 1
  sed -i '/^  budget_usd: 6$/d' "$F"
  _pl_refused 'limits.budget_usd: missing: every run needs a budget in US dollars'
}

test_pipeline_validate_refuses_a_sandbox_step_asking_for_host_keys() {
  _pl_ws || return 1
  sed -i 's/^      CARGO_BUILD_JOBS: "4"$/&\n      GITHUB: ${XDG_CONFIG_HOME}\/gh\/hosts.yml\n      DEPLOY: keys\/deploy.pem\n      GIT_SSH_COMMAND: ssh -i deploy/' "$F"
  _pl_refused \
    "steps.implement.env.GITHUB: a step that runs in a sandbox cannot ask for host keys or secrets: its value expands something" \
    "steps.implement.env.DEPLOY: a step that runs in a sandbox cannot ask for host keys or secrets: it names a key file (deploy.pem)" \
    "steps.implement.env.GIT_SSH_COMMAND: a step that runs in a sandbox cannot ask for host keys or secrets: GIT_SSH_COMMAND is a command"
}

# A name alone refuses nothing: with every expansion refused, a plain value
# cannot fetch a host secret.
test_pipeline_a_sandbox_variable_named_like_a_key_with_a_plain_value_is_fine() {
  _pl_ws || return 1
  sed -i 's/^      CARGO_BUILD_JOBS: "4"$/&\n      CACHE_KEY: v1\n      PASS: "2"/' "$F"
  local out rc=0
  out="$(_pl celestial 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out" >&2; return 1; }
}

test_pipeline_validate_refuses_a_credential_in_a_scripts_command() {
  _pl_ws || return 1
  local tok="gh""p_0123456789abcdefghijABCDEFGHIJ"
  sed -i "s|^    run: cel pr land {pr}\$|    run: 'curl -H \"Authorization: Bearer $tok\" https://example.com/{pr}'|" "$F"
  _pl_refused "steps.land.run: its value is shaped like a credential: a credential is never written into a pipeline file, nor into the command a step runs"
}

test_pipeline_validate_refuses_a_product_the_workspace_does_not_have() {
  _pl_ws || return 1
  sed 's/^pipeline: celestial$/pipeline: widget/' "$F" >"$T/.cel/pipelines/widget.yaml"
  local out rc=0
  out="$(_pl widget 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" 'pipeline: "widget" is not a product of the workspace' || return 1
  assert_contains "$out" '(its products: celestial)'
}

test_pipeline_validate_with_no_argument_checks_every_file_in_the_workspace() {
  _pl_ws || return 1
  printf 'pipeline: widget\n' >"$T/.cel/pipelines/widget.yaml"
  local out rc=0 j
  out="$(_pl 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "celestial.yaml: valid" || return 1
  assert_contains "$out" "widget.yaml: version: missing" || return 1
  j="$(_pl --json 2>/dev/null)" || true
  assert_eq "$(jq -c '[.[] | {f: (.file | split("/") | last), valid}]' <<<"$j")" \
    '[{"f":"celestial.yaml","valid":true},{"f":"widget.yaml","valid":false}]' || return 1
  assert_eq "$(jq -r '.[1].problems | map(.field) | index("limits.budget_usd") != null' <<<"$j")" true
}

test_pipeline_a_workspace_without_pipeline_files_has_nothing_to_validate() {
  _pl_ws || return 1
  rm -rf "$T/.cel/pipelines"
  local out rc=0
  out="$(_pl 2>&1)" || rc=$?
  assert_eq "$rc" 0 || return 1
  assert_contains "$out" "no pipeline files in $T/.cel/pipelines" || return 1
  rc=0; out="$(_pl celestial 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "celestial.yaml: (file): does not exist"
}

test_pipeline_validate_says_what_yq_could_not_read() {
  _pl_ws || return 1
  printf 'pipeline: celestial\nsteps: [\n' >"$F"
  _pl_refused 'celestial.yaml: (file): is not YAML that can be read:'
}
