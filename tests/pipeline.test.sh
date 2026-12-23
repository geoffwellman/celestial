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
  # the box declares the reviewer and QA agent the example names
  mkdir -p "$XDG_DATA_HOME/cel/shared"
  printf '%s\n' 'version: 1' 'agents:' '  - name: reviewer' '    kind: reviewer' '  - name: qa' '    kind: qa' '    focus: browser' >"$XDG_DATA_HOME/cel/shared/agents.yaml"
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
  assert_contains "$out" "celestial.yaml: valid - 6 steps (intake > implement > review > qa > checkpoint > land)"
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

# A STEP'S TIMEOUT is a duration with its unit, no more than the run's whole
# active time, and for agent and script steps; each refusal names the step.
test_pipeline_validate_checks_a_steps_timeout() {
  _pl_ws || return 1
  grep -qx '    timeout: 2h' "$F" || { echo "the example gives implement no timeout of 2h"; return 1; }
  sed -i 's/^    timeout: 2h$/    timeout: 4h/' "$F"
  _pl_refused "steps.implement.timeout: implement's timeout, 4h, is more than the whole run's active time (limits.active_time: 3h): a round of implement that long would take the run past its cap" || return 1
  sed -i 's/^    timeout: 4h$/    timeout: 90/' "$F"
  _pl_refused "steps.implement.timeout: implement's timeout must be a duration of a minute or more, such as 30m, 2h or 1h30m, not a number (a number has no unit)" || return 1
  sed -i 's/^    timeout: 90$/    timeout: 90m/; s/^    mode: record-only$/&\n    timeout: 5m/' "$F"
  _pl_refused "steps.checkpoint.timeout: is for agent and script steps: an owner decision waits for a person, however long, and the checkpoint's call has the default timeout" \
    "celestial.yaml: not valid - 1 problem"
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

# validate --json carries the file as written and, valid, the pipeline as
# read (the dashboard's Pipelines screen draws it); invalid, no pipeline.
test_pipeline_validate_json_gives_the_text_and_the_pipeline_as_read() {
  _pl_ws || return 1
  local j
  j="$(_pl celestial --json)" || { echo "$j"; return 1; }
  assert_eq "$(jq -r '.[0].text' <<<"$j")" "$(cat "$F")" || return 1
  assert_eq "$(jq -c '[.[0].pipeline.steps[] | "\(.id):\(.kind):\(.lifespan // "-"):\(.runs_on | if type == "string" then . else .sandbox end)"]' <<<"$j")" \
    '["intake:agent:long-lived:host","implement:agent:one-time:daytona","review:agent:long-lived:host","qa:agent:long-lived:host","checkpoint:decision:-:host","land:script:-:host"]' || return 1
  assert_eq "$(jq -c '[.[0].pipeline.limits | .budget_usd == 6, .active_time_secs, .back_edges] + [.[0].pipeline.recurring]' <<<"$j")" '[true,10800,3,[]]' || return 1
  sed -i 's/^    kind: script$/    kind: shell/' "$F"
  j="$(_pl celestial --json)" || true
  assert_eq "$(jq -c '[.[0].valid, .[0].pipeline, (.[0].text | test("kind: shell"))]' <<<"$j")" '[false,null,true]'
}

# SAVE WRITES THE FILE, CHECKED FIRST (docs/pipelines.md "Saving"): a valid
# one from --file or piped in replaces the product's file at once, with
# validate's line; nothing is left beside it.
_pl_save() { (cd "$T" && "$CEL_ROOT/bin/cel" pipeline save "$@"); }
test_pipeline_save_writes_a_valid_file_at_once() {
  _pl_ws || return 1
  local D="$T/draft.yaml" out rc=0
  mv "$F" "$D"
  out="$(_pl_save celestial --file "$D" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "$F: valid - 6 steps (intake > implement > review > qa > checkpoint > land)" || return 1
  assert_contains "$out" "saved $F" || return 1
  cmp -s "$D" "$F" || { echo "the saved file is not the draft"; return 1; }
  sed 's/^  budget_usd: 6$/  budget_usd: 7/' "$D" >"$T/seven.yaml"
  rc=0; out="$(_pl_save celestial <"$T/seven.yaml" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; return 1; }
  cmp -s "$T/seven.yaml" "$F" || { echo "the piped draft was not saved"; return 1; }
  assert_eq "$(find "$T/.cel/pipelines" -mindepth 1 -printf '%f\n')" celestial.yaml
}

# WHILE IT IS NOT VALID NOTHING IS WRITTEN, and save says why in validate's
# own words: the same lines validate prints for that text in that file.
test_pipeline_save_refuses_an_invalid_file_in_validates_words() {
  _pl_ws || return 1
  local before rc=0 out want
  before="$(cat "$F")"
  for edit in 's/^    run: cel pr land {pr}$/&\n    colour: blue/' 's/^steps:$/steps: [/'; do
    sed "$edit" "$F" >"$T/bad.yaml"
    cp "$F" "$T/good.yaml"; cp "$T/bad.yaml" "$F"
    want="$(_pl celestial 2>&1)" || true; cp "$T/good.yaml" "$F"
    rc=0; out="$(_pl_save celestial --file "$T/bad.yaml" 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { printf '%s\n' "$out"; return 1; }
    assert_eq "$(grep -v '^cel pipeline save: ' <<<"$out")" "$want" || return 1
    assert_contains "$out" "cel pipeline save: nothing written - $F is as it was" || return 1
    assert_eq "$(cat "$F")" "$before" || return 1
  done
  assert_contains "$want" "celestial.yaml: (file): is not YAML that can be read:" || return 1
  assert_eq "$(find "$T/.cel/pipelines" -mindepth 1 -printf '%f\n')" celestial.yaml
}

# Another product's file is refused, and so is a product the workspace has
# not: in each case no file is made.
test_pipeline_save_refuses_another_products_file_and_one_the_workspace_lacks() {
  _pl_ws || return 1
  local out rc=0
  out="$(_pl_save widget --file "$F" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" 'widget.yaml: pipeline: "celestial" does not match the file'"'"'s name (widget.yaml)' || return 1
  sed 's/^pipeline: celestial$/pipeline: gadget/' "$F" >"$T/gadget.yaml"
  rc=0; out="$(_pl_save gadget --file "$T/gadget.yaml" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" 'gadget.yaml: pipeline: "gadget" is not a product of the workspace' || return 1
  assert_eq "$(find "$T/.cel/pipelines" -mindepth 1 -printf '%f\n')" celestial.yaml
}

# A STEP A RECURRING JOB OWNS is one the engine does not run yet. Validate,
# save (and --check) and run start refuse it, naming the step and what to use
# instead; a run already made from the file still shows.
_pl_recurring_review() { # the example's review, owned by a recurring job
  sed -i 's/^    owner: shared:reviewer$/    owner: reviewer/' "$F"
  printf 'recurring:\n  - id: reviewer\n    trigger: pr_head\n' >>"$F"
}
WANT_JOB='steps.review.owner: "reviewer" is a recurring job, and the run engine does not run a step a recurring job owns yet (its agent runs on its own triggers only): use owner: shared:reviewer (the box'"'"'s shared reviewer, which fits what the step returns), or owner: product-agent'
test_pipeline_validate_refuses_a_step_a_recurring_job_owns_and_names_what_to_use() {
  _pl_ws || return 1
  _pl_recurring_review
  _pl_refused "$WANT_JOB" "celestial.yaml: not valid - 1 problem"
}

test_pipeline_save_and_run_start_refuse_a_step_a_recurring_job_owns() {
  _pl_ws || return 1
  local good="$T/good.yaml" out rc=0
  cp "$F" "$good"
  _pl_recurring_review
  cp "$F" "$T/bad.yaml"
  cp "$good" "$F"
  out="$(_pl_save celestial --file "$T/bad.yaml" --check 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "$WANT_JOB" || return 1
  rc=0; out="$(_pl_save celestial --file "$T/bad.yaml" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "$WANT_JOB" || return 1
  assert_contains "$out" "nothing written - $F is as it was" || return 1
  assert_eq "$(cat "$F")" "$(cat "$good")" || return 1
  cp "$T/bad.yaml" "$F"
  rc=0; out="$(_run start celestial --request "Add a dark mode" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "$WANT_JOB" || return 1
  assert_eq "$(ls "$T/.cel/runs" 2>/dev/null)" "" || return 1
  out="$(_pl_save celestial --file "$T/bad.yaml" --check --json 2>/dev/null)" || true
  assert_eq "$(jq -r '.problems[0].field' <<<"$out")" "steps.review.owner"
}

# validate --json gives the pipeline its own rules read for a file the box
# refuses (the dashboard lists its steps and jobs), and says why it is not valid.
test_pipeline_validate_json_gives_a_box_refused_file_the_pipeline_its_own_rules_read() {
  _pl_ws || return 1
  rm "$XDG_DATA_HOME/cel/shared/agents.yaml"
  local j
  j="$(_pl celestial --json)" || true
  assert_eq "$(jq -c '[.[0].valid, (.[0].pipeline | type), (.[0].problems | map(.field) | sort)]' <<<"$j")" \
    '[false,"object",["steps.qa.owner","steps.review.owner"]]' || return 1
  assert_eq "$(jq -c '[.[0].pipeline.steps[] | .owner]' <<<"$j")" '["product-agent",null,"shared:reviewer","shared:qa",null,null]' || return 1
  _pl_recurring_review
  j="$(_pl celestial --json)" || true
  assert_eq "$(jq -c '[.[0].valid, (.[0].pipeline.recurring | map(.id))]' <<<"$j")" '[false,["reviewer"]]'
}

test_pipeline_a_run_made_before_the_rule_still_shows() {
  _pl_ws || return 1
  _pl_recurring_review
  local id=261223-100000-a1b2 R out rc=0
  R="$T/.cel/runs/celestial/$id"
  mkdir -p "$R"
  jq -cn --argjson p "$(yq -c . "$F")" \
    '{seq: 1, at: "2026-12-23T10:00:00+11:00", by: "owner", event: "run_created",
      pipeline: $p, start: "owner", input: {request: "Add a dark mode"}}' >"$R/events.jsonl" || return 1
  rc=0; out="$(_pl celestial 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "$WANT_JOB" || return 1
  assert_eq "$(_run show celestial "$id" --json | jq -c '[.status, .at]')" '["new","intake"]' || return 1
  assert_contains "$(_run show celestial "$id")" "review"
}

# THE OWNER'S ALONE. An agent - by its own role, or by its launch above it
# when it dropped the role - is refused and nothing is written; it may still
# check a draft. A person's shell saves (above).
test_pipeline_save_is_refused_to_an_agent_who_may_still_check() {
  _pl_ws || return 1
  local out rc=0 before P
  before="$(cat "$F")"
  sed 's/^  budget_usd: 6$/  budget_usd: 7/' "$F" >"$T/seven.yaml"
  out="$(cd "$T" && CEL_ROLE=solo CEL_INBOX_ME=celestial-orch "$CEL_ROOT/bin/cel" pipeline save celestial --file "$T/seven.yaml" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "cel pipeline save: celestial's pipeline is the owner's to save, and this is an agent (celestial-orch) - nothing written" || return 1
  assert_eq "$(cat "$F")" "$before" || return 1
  P="$(mktemp -d)"
  rc=0; out="$(mkdir -p "$P/$BASHPID" "$P/4242"
    printf '%s\0' CEL_ROLE=solo CEL_INBOX_ME=celestial-orch > "$P/4242/environ"
    printf '4242 (omp) S 1 1 1' > "$P/4242/stat"
    printf '%s\0' HOME=/h > "$P/$BASHPID/environ"
    printf '%s (bash) S 4242 1 1' "$BASHPID" > "$P/$BASHPID/stat"
    cd "$T" && CEL_PROC_DIR="$P" "$CEL_ROOT/bin/cel" pipeline save celestial --file "$T/seven.yaml" --json 2>&1)" || rc=$?
  rm -rf "$P"
  assert_eq "$rc" 1 || return 1
  assert_eq "$(jq -r '[.saved, (.refused | test("this is an agent \\(celestial-orch\\)"))] | @csv' <<<"$out")" 'false,true' || return 1
  assert_eq "$(cat "$F")" "$before" || return 1
  rc=0; out="$(cd "$T" && CEL_ROLE=solo "$CEL_ROOT/bin/cel" pipeline save celestial --file "$T/seven.yaml" --check 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "$F: valid - 6 steps" || return 1
  assert_eq "$(cat "$F")" "$before"
}

# A RUN'S RECORD, FROM OUTSIDE (docs/pipelines.md "Runs"): the real runtime's
# `cel pipeline run show|list`, through bin/cel, on a run of the page's own
# example pipeline whose log is written here line by line as the run engine
# writes it. The page's show output is compared with what show prints, and
# the log lines the page shows must be lines of this log. (Writing - the lock,
# the checks on each event, two writers at once - is proven by the cargo
# tests in rust/crates/cel-pipeline/tests/run.rs.)
_RUN_ID=261207-100000-a1b2
_run_ws() { # -> T and F (as _pl_ws) and R, the run's folder
  _pl_ws || return 1
  R="$T/.cel/runs/celestial/$_RUN_ID"
  mkdir -p "$R"
  jq -cn --argjson p "$(yq -c . "$F")" \
    '{seq: 1, at: "2026-12-07T10:00:00+11:00", by: "owner", event: "run_created",
      pipeline: $p, start: "owner", input: {request: "Say how long each step took, in cel pipeline run show"}}' \
    >"$R/events.jsonl" || return 1
  cat >>"$R/events.jsonl" <<'LOG'
{"seq":2,"at":"2026-12-07T10:00:05+11:00","by":"steward","event":"step_started","step":"intake"}
{"seq":3,"at":"2026-12-07T10:04:10+11:00","by":"steward","event":"step_returned","step":"intake","handover":{"acceptance_criteria":[{"id":"a1","text":"run show gives each step's active time"}],"base_ref":"main","owned_files":["rust/crates/cel-pipeline/**"],"size_estimate":1,"task":"Say how long each step took, in cel pipeline run show"}}
{"seq":4,"at":"2026-12-07T10:04:10+11:00","by":"steward","event":"cost","step":"intake","usd":0.08}
{"seq":5,"at":"2026-12-07T10:04:15+11:00","by":"steward","event":"moved","from":"intake","to":"implement"}
{"seq":6,"at":"2026-12-07T10:04:20+11:00","by":"steward","event":"step_started","step":"implement"}
{"seq":7,"at":"2026-12-07T10:41:00+11:00","by":"steward","event":"step_returned","step":"implement","handover":{"branch":"CEL-AH-261207-step-times","head":"4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182","plan":"Sum each step's rounds; print them beside its cost","pr":"celestial#460","summary":"run show prints each step's active time","tests_added":["tests/pipeline.test.sh"]}}
{"seq":8,"at":"2026-12-07T10:41:00+11:00","by":"steward","event":"cost","step":"implement","usd":1.12}
{"seq":9,"at":"2026-12-07T10:41:05+11:00","by":"steward","event":"moved","from":"implement","to":"review"}
{"seq":10,"at":"2026-12-07T10:41:10+11:00","by":"steward","event":"step_started","step":"review"}
{"seq":11,"at":"2026-12-07T10:57:40+11:00","by":"steward","event":"step_returned","step":"review","handover":{"findings":[{"severity":"major","text":"No test for a run with a step still running","place":"tests/pipeline.test.sh"}],"scope_drift":"none","verdict":"changes"}}
{"seq":12,"at":"2026-12-07T10:57:40+11:00","by":"celestial-pr-460-review","event":"verdict","step":"review","verdict":"changes","head":"4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182","note":"a running step is not tested"}
{"seq":13,"at":"2026-12-07T10:57:45+11:00","by":"steward","event":"moved","from":"review","to":"implement","rule":0,"if":"verdict=changes"}
{"seq":14,"at":"2026-12-07T10:58:00+11:00","by":"steward","event":"step_started","step":"implement"}
{"seq":15,"at":"2026-12-07T11:12:30+11:00","by":"steward","event":"step_returned","step":"implement","handover":{"branch":"CEL-AH-261207-step-times","head":"9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8d","plan":"Sum each step's rounds; print them beside its cost","pr":"celestial#460","summary":"run show prints each step's active time, a running round's too","tests_added":["tests/pipeline.test.sh"]}}
{"seq":16,"at":"2026-12-07T11:12:30+11:00","by":"steward","event":"cost","step":"implement","usd":0.64}
{"seq":17,"at":"2026-12-07T11:12:35+11:00","by":"steward","event":"moved","from":"implement","to":"review"}
{"seq":18,"at":"2026-12-07T11:12:40+11:00","by":"steward","event":"step_started","step":"review"}
{"seq":19,"at":"2026-12-07T11:20:10+11:00","by":"steward","event":"step_returned","step":"review","handover":{"findings":[],"scope_drift":"none","verdict":"approved"}}
{"seq":20,"at":"2026-12-07T11:20:10+11:00","by":"celestial-pr-460-review","event":"verdict","step":"review","verdict":"approved","head":"9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8d"}
{"seq":21,"at":"2026-12-07T11:20:10+11:00","by":"steward","event":"cost","step":"review","usd":0.2}
{"seq":22,"at":"2026-12-07T11:20:15+11:00","by":"steward","event":"moved","from":"review","to":"qa"}
{"seq":23,"at":"2026-12-07T11:20:15+11:00","by":"steward","event":"step_skipped","step":"qa","reason":"the change touches no path under tools/dash/**"}
{"seq":24,"at":"2026-12-07T11:20:20+11:00","by":"steward","event":"moved","from":"qa","to":"checkpoint"}
LOG
}
_run() { (cd "$T" && "$CEL_ROOT/bin/cel" pipeline run "$@"); }
# The lines of the page's code block that follow its line <first>, up to the
# block's end.
_page_block() {
  awk -v first="$1" '$0 == first { on = 1; next } on && /^```$/ { exit } on' "$CEL_ROOT/docs/pipelines.md"
}

test_pipeline_run_show_prints_the_documented_run() {
  _run_ws || return 1
  local want got rc=0
  want="$(_page_block "\$ cel pipeline run show celestial $_RUN_ID")"
  [ -n "$want" ] || { echo "the show example was not found in docs/pipelines.md"; return 1; }
  got="$(_run show celestial "$_RUN_ID" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$got" >&2; return 1; }
  assert_eq "$got" "$want"
}

test_pipeline_run_the_documented_log_lines_are_lines_of_a_real_log() {
  _run_ws || return 1
  local l n=0
  while IFS= read -r l; do
    [[ "$l" == *'"pipeline":{...}'* ]] && continue
    grep -qxF -- "$l" "$R/events.jsonl" || { echo "not a line of the log: $l"; return 1; }
    n=$((n + 1))
  done < <(_page_block '```jsonl')
  [ "$n" -ge 4 ] || { echo "the page shows $n log lines"; return 1; }
}

test_pipeline_run_show_json_gives_steps_states_handover_verdicts_and_costs() {
  _run_ws || return 1
  local j
  j="$(_run show celestial "$_RUN_ID" --json)" || return 1
  assert_eq "$(jq -c '[.status, .at, .events, .cost_usd, .budget_usd == 6]' <<<"$j")" '["running","checkpoint",24,2.04,true]' || return 1
  assert_eq "$(jq -c '[.steps[] | [.id, .state, .rounds]]' <<<"$j")" \
    '[["intake","returned",1],["implement","returned",2],["review","returned",2],["qa","skipped",0],["checkpoint","pending",0],["land","pending",0]]' || return 1
  assert_eq "$(jq -r '.steps[1].handover.head' <<<"$j")" 9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8d || return 1
  assert_eq "$(jq -c '[.steps[2].verdicts[] | [.verdict, .by]]' <<<"$j")" \
    '[["changes","celestial-pr-460-review"],["approved","celestial-pr-460-review"]]' || return 1
  assert_eq "$(jq -c '[.steps[1].cost_usd, .steps[1].active_secs]' <<<"$j")" '[1.76,3070]' || return 1
  assert_eq "$(jq -c '.moves[2] | [.from, .to, .rule]' <<<"$j")" '["review","implement",0]'
}

test_pipeline_run_list_lists_the_workspaces_runs() {
  _run_ws || return 1
  local out rc=0
  out="$(_run list 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out" >&2; return 1; }
  assert_eq "$out" "celestial  $_RUN_ID  running, at checkpoint  USD 2.04  started 2026-12-07T10:00:00+11:00" || return 1
  assert_eq "$(_run list celestial --json | jq -c '[.[] | [.product, .id, .status, .at]]')" "[[\"celestial\",\"$_RUN_ID\",\"running\",\"checkpoint\"]]" || return 1
  assert_eq "$(_run list widget)" "no runs of widget in $T/.cel/runs"
}

test_pipeline_run_show_refuses_a_run_that_is_not_there() {
  _run_ws || return 1
  local out rc=0
  out="$(_run show celestial 261207-100000-ffff 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "celestial has no run 261207-100000-ffff" || return 1
  rc=0; out="$(_run show celestial ../../pipelines 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" '"../../pipelines" is not a run id' || return 1
  rc=0; out="$(_run show celestial 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  assert_contains "$out" "show takes a product and a run id"
}

# The log is the whole truth, so a line that is not an event of the run is
# shown, not hidden, and the state comes from the rest - and the run is
# halted while it is there.
test_pipeline_run_show_says_which_lines_of_the_log_it_left_out() {
  _run_ws || return 1
  printf '%s\n' '{"seq":25,"at":"2026-12-07T11:21:00+11:00","by":"someone","event":"step_started","step":"land"}' >>"$R/events.jsonl"
  local out rc=0
  out="$(_run show celestial "$_RUN_ID" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || return 1
  assert_contains "$out" "celestial run $_RUN_ID: halted: its record has 1 problem (line 25 (seq 25): the run is at checkpoint, not land" || return 1
  assert_contains "$out" "line 25 (seq 25): the run is at checkpoint, not land" || return 1
  assert_eq "$(_run show celestial "$_RUN_ID" --json | jq -c '[.status, .at]')" '["halted","checkpoint"]'
}

# THE RUN ENGINE, FROM OUTSIDE (docs/pipelines.md "Moving runs"): the real
# `cel pipeline tick`, filing and reading real cards through `cel decide`
# in a mailbox of the test's own. (Each rule on its own, on a fixed clock
# with a fake decide, is proven by rust/crates/cel-pipeline/tests/engine.rs.)
_tick_inbox() {
  export CEL_INBOX_DIR="$T/inbox"
  mkdir -p "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/demo.jsonl"
}
_tick() { (cd "$T" && "$CEL_ROOT/bin/cel" pipeline tick "$@"); }
_cards() { jq -sc '[.[] | select(.kind == "decision")]' "$CEL_INBOX_DIR/demo.jsonl"; }

test_pipeline_tick_parks_a_run_at_its_budget_with_one_whole_card_and_follows_the_answer() {
  _run_ws || return 1
  _tick_inbox || return 1
  # a late bill takes the run, at checkpoint, past its USD 6 budget
  printf '%s\n' '{"seq":25,"at":"2026-12-07T11:21:00+11:00","by":"steward","event":"cost","usd":4}' >>"$R/events.jsonl"
  local out rc=0 cards id
  out="$(_tick 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out" >&2; return 1; }
  assert_contains "$out" "celestial run $_RUN_ID: parked at limits.budget_usd on its way from checkpoint to checkpoint: it has spent USD 6.04 of its USD 6.00 budget" || return 1
  assert_contains "$out" "celestial run $_RUN_ID: filed card " || return 1
  cards="$(_cards)"
  assert_eq "$(jq length <<<"$cards")" 1 || return 1
  id="$(jq -r '.[0].id' <<<"$cards")"
  # every field of the card, filled through cel decide ask
  assert_eq "$(jq -r '.[0] | [.asker, .group_key, (.options | map(.label) | join(","))] | join(" ")' <<<"$cards")" \
    "celestial-orch celestial-run-limits go on,stop" || return 1
  assert_eq "$(jq -r '.[0] | [.happened, .choice, .if_ignored, .options[0].effect, .options[1].effect] | map(length > 20) | all' <<<"$cards")" true || return 1
  assert_contains "$(jq -r '.[0].happened' <<<"$cards")" "it has spent USD 6.04 of its USD 6.00 budget" || return 1
  assert_eq "$(jq -r '.[0].choice' <<<"$cards")" "Let celestial run $_RUN_ID go into checkpoint, or stop it here?" || return 1
  assert_eq "$(_run show celestial "$_RUN_ID" --json | jq -c --arg id "$id" '[.status, .card == $id, .parked_at]')" '["waiting",true,"limits.budget_usd"]' || return 1

  # parked: the next ticks file nothing more and write nothing
  local before; before="$(cat "$R/events.jsonl")"
  out="$(_tick 2>&1)" || return 1
  assert_eq "$out" "" || return 1
  assert_eq "$(_cards | jq length)" 1 || return 1
  assert_eq "$(cat "$R/events.jsonl")" "$before" || return 1

  # the owner answers go on: his decision, then the move, and the budget once more
  out="$(CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$id" --option 1 --by owner 2>&1)" \
    || { printf 'cel decide answer failed: %s\n' "$out"; return 1; }
  # the step it goes on to starts in the same pass: the checkpoint, asked
  # of a stub forge that knows no PR, so it ends at once
  printf '#!/bin/sh\nexit 1\n' >"$T/gh" && chmod +x "$T/gh"
  out="$(CEL_FORGE_GH="$T/gh" _tick 2>&1)" || { printf '%s\n' "$out" >&2; return 1; }
  assert_eq "$out" "celestial run $_RUN_ID: the owner answered card $id \"go on\": moved ask > checkpoint, with limits.budget_usd once more
celestial run $_RUN_ID: started checkpoint (round 1): the checkpoint calls celestial#460" || return 1
  assert_eq "$(tail -n 3 "$R/events.jsonl" | jq -sc '[.[] | [.by, .event, .to // .step]]')" '[["owner","decided","checkpoint"],["steward","moved","checkpoint"],["steward","step_started","checkpoint"]]' || return 1
  assert_eq "$(_run show celestial "$_RUN_ID" --json | jq -c '[.status, .at, .grants]')" '["running","checkpoint",{"limits.budget_usd":1}]' || return 1
  local i; for i in $(seq 1 100); do [ -f "$R/steps/checkpoint.1/exit" ] && return 0; sleep 0.1; done
  echo "the checkpoint's command never ended"; return 1
}

test_pipeline_tick_halts_a_run_whose_record_has_a_gap_with_one_card() {
  _run_ws || return 1
  _tick_inbox || return 1
  printf '%s\n' '{"seq":27,"at":"2026-12-07T11:21:00+11:00","by":"steward","event":"cost","usd":1}' >>"$R/events.jsonl"
  local out rc=0 cards
  out="$(_tick 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out" >&2; return 1; }
  assert_contains "$out" "celestial run $_RUN_ID: halted: its record has a problem (line 25 (seq 27): its seq should be 25, one more than the event before it) - filed card " || return 1
  [ -f "$R/halt.json" ] || { echo "no halt marker"; return 1; }
  cards="$(_cards)"
  assert_eq "$(jq -r '.[0] | [.title, (.options | map(.label) | join(","))] | join(" / ")' <<<"$cards")" \
    "celestial run $_RUN_ID is halted: its record has problems / repaired,end" || return 1
  assert_eq "$(jq -r '.[0] | [.happened, .choice, .if_ignored, .options[0].effect, .options[1].effect] | map(length > 20) | all' <<<"$cards")" true || return 1
  assert_eq "$(_run show celestial "$_RUN_ID" --json | jq -r .status)" halted || return 1
  # one card, however often the engine passes
  out="$(_tick 2>&1)" || return 1
  assert_eq "$out" "" || return 1
  assert_eq "$(_cards | jq length)" 1
}

# `cel pipeline resume` lifts the owner's stop of a recurring job: an agent
# is refused and nothing is written; the owner's shell records it.
test_pipeline_resume_is_the_owners_and_refused_to_an_agent() {
  _pl_ws || return 1
  printf 'recurring:\n  - id: reviewer\n    trigger: pr_head\n' >>"$F"
  local out rc=0 ev="$T/.cel/recurring/celestial/reviewer/events.jsonl"
  out="$(cd "$T" && CEL_ROLE=solo CEL_INBOX_ME=celestial-orch "$CEL_ROOT/bin/cel" pipeline resume celestial reviewer 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "is the owner's, and this is an agent (celestial-orch) - nothing done" || return 1
  [ ! -e "$ev" ] || { echo "an agent's resume was recorded"; return 1; }
  out="$(cd "$T" && "$CEL_ROOT/bin/cel" pipeline resume celestial reviewer 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "celestial-job-reviewer's jobs run again" || return 1
  assert_eq "$(jq -r .event "$ev")" resumed
}

# THE OWNER'S OWN ASK (docs/pipelines.md "Starting a run from an ask"): `cel
# pipeline run start` from a person's shell makes a run of the product's
# pipeline at its first step, started by the owner and written by him, the
# ask its input, and says so; show says who asked. It runs no step: the
# steward's next pass of the run engine does.
test_pipeline_run_start_makes_the_owners_ask_a_run_at_its_first_step() {
  _pl_ws || return 1
  local out rc=0 id j
  out="$(_run start celestial --request "Say how long each step took" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; return 1; }
  id="$(ls "$T/.cel/runs/celestial")"
  assert_eq "$out" "started celestial run $id at intake, asked by the owner: the steward's next pass starts intake (cel pipeline run show celestial $id)" || return 1
  assert_eq "$(jq -c '[.seq, .event, .by, .start, .input, has("a2a")]' "$T/.cel/runs/celestial/$id/events.jsonl")" \
    '[1,"run_created","owner","owner",{"request":"Say how long each step took"},false]' || return 1
  assert_eq "$(_run show celestial "$id" --json | jq -c '[.status, .at, .start, .created_by, .events]')" '["new","intake","owner","owner",1]' || return 1
  assert_contains "$(_run show celestial "$id")" "asked by the owner: Say how long each step took" || return 1
  j="$(_run start celestial --request "Add a dark mode" --json)" || { echo "$j"; return 1; }
  assert_eq "$(jq -c '[.started, .product, .at, (.id | test("^[0-9]{6}-[0-9]{6}-[0-9a-f]{4}$")), (.record | endswith("/events.jsonl"))]' <<<"$j")" \
    '[true,"celestial","intake",true,true]' || return 1
  assert_eq "$(_run list celestial --json | jq -c '[.[] | .input.request] | sort')" '["Add a dark mode","Say how long each step took"]'
}

# THE OWNER'S ALONE, AND HIS PIPELINE'S `start` SAYS SO. An agent - by its
# own role, or by its launch above it - is refused and no run is made; so is
# a pipeline whose start does not name owner, a product with no file, and an
# empty ask.
test_pipeline_run_start_is_refused_to_an_agent_and_where_the_pipeline_is_not_the_owners_to_start() {
  _pl_ws || return 1
  local out rc=0 P
  out="$(cd "$T" && CEL_ROLE=solo CEL_INBOX_ME=celestial-orch "$CEL_ROOT/bin/cel" pipeline run start celestial --request "Add a widget" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$out" "cel pipeline run start: starting a run of celestial from an ask is the owner's, and this is an agent (celestial-orch) - no run started; tell the owner what to ask for" || return 1
  P="$(mktemp -d)"
  rc=0; out="$(mkdir -p "$P/$BASHPID" "$P/4242"
    printf '%s\0' CEL_ROLE=solo CEL_INBOX_ME=celestial-orch > "$P/4242/environ"
    printf '4242 (omp) S 1 1 1' > "$P/4242/stat"
    printf '%s\0' HOME=/h > "$P/$BASHPID/environ"
    printf '%s (bash) S 4242 1 1' "$BASHPID" > "$P/$BASHPID/stat"
    cd "$T" && CEL_PROC_DIR="$P" "$CEL_ROOT/bin/cel" pipeline run start celestial --request "Add a widget" --json 2>&1)" || rc=$?
  rm -rf "$P"
  assert_eq "$rc" 1 || return 1
  assert_eq "$(jq -r '[.started, (.refused | test("this is an agent \\(celestial-orch\\) - no run started"))] | @csv' <<<"$out")" 'false,true' || return 1
  rc=0; out="$(_run start celestial --request "  " 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "cel pipeline run start: the ask is empty" || return 1
  sed -i 's/^start: \[owner, a2a\]$/start: [a2a]/' "$F"
  grep -qx 'start: \[a2a\]' "$F" || { echo "the example's start was not found"; return 1; }
  rc=0; out="$(_run start celestial --request "Add a widget" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$out" "cel pipeline run start: celestial's pipeline is started by a2a, not owner" || return 1
  rm "$F"
  rc=0; out="$(_run start celestial --request "Add a widget" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "cel pipeline run start: celestial has no pipeline file" || return 1
  rc=0; out="$(_run start celestial 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  assert_contains "$out" "start takes the owner's ask: --request <text>" || return 1
  [ ! -e "$T/.cel/runs" ] || { echo "a refused ask left a run: $(find "$T/.cel/runs")"; return 1; }
}

# SHARED AGENTS, FROM OUTSIDE (docs/shared-agents.md): the box's file is
# this test's own XDG_DATA_HOME's. A workspace whose products widget and
# gadget each name the box's shared reviewer on their review step and its
# QA agent on their QA step -> T (the workspace), B (the box's file, which
# declares both).
_sh_ws() {
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  trap 'rm -rf "$T"' EXIT
  printf 'name: demo\nrepos:\n  - name: widget\n  - name: gadget\n' >"$T/workspace.yaml"
  mkdir -p "$T/.cel/pipelines" "$XDG_DATA_HOME/cel/shared"
  local p
  for p in widget gadget; do
    cat >"$T/.cel/pipelines/$p.yaml" <<YAML
pipeline: $p
version: 1
limits:
  budget_usd: 5
  active_time: 2h
  back_edges: 3
steps:
  - id: implement
    kind: agent
    lifespan: long-lived
    owner: product-agent
    takes: {request: text}
    returns: {pr: pr, head: sha}
  - id: review
    kind: agent
    lifespan: long-lived
    owner: shared:reviewer
    takes: {pr: pr, head: sha}
    returns:
      verdict: approved|changes
    next:
      - { if: verdict=changes, to: implement }
  - id: qa
    kind: agent
    lifespan: long-lived
    owner: shared:qa
    takes: {pr: pr, head: sha}
    returns:
      outcome: pass|fail|untraceable
  - id: land
    kind: script
    run: cel pr land {pr}
    takes: {pr: pr}
YAML
  done
  B="$XDG_DATA_HOME/cel/shared/agents.yaml"
  printf '%s\n' 'version: 1' 'agents:' '  - name: reviewer' '    kind: reviewer' '  - name: qa' '    kind: qa' '    focus: browser' >"$B"
}
_shared() { (cd "$T" && "$CEL_ROOT/bin/cel" shared "$@"); }

test_shared_validate_checks_the_boxs_file() {
  _sh_ws || return 1
  local out rc=0
  out="$(_shared validate 2>&1)" || { echo "$out"; return 1; }
  assert_eq "$out" "$B: valid - 2 shared agents: reviewer (reviewer), qa (qa, focus browser)" || return 1
  assert_eq "$(_shared validate --json | jq -c '[.valid, .exists, [.agents[] | "\(.name):\(.kind):\(.focus):\(.concurrency)"]]')" \
    '[true,true,["reviewer:reviewer:null:1","qa:qa:browser:1"]]' || return 1
  sed -i 's/focus: browser/focus: tablet/' "$B"
  out="$(_shared validate 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "$B: agents.qa.focus: \"tablet\" is not a QA focus pack (core/roles/focus/qa/): browser, exploratory, mobile-device" || return 1
  assert_contains "$out" "$B: not valid - 1 problem" || return 1
  rm "$B"
  out="$(_shared validate 2>&1)" || { echo "$out"; return 1; }
  assert_eq "$out" "$B: no such file - the box declares no shared agents"
}

# Both products' pipelines name the box's shared agents, and validate and
# save take them; validate --json gives the owner as written. Once the box
# no longer declares one, each is refused, saying so, and save writes
# nothing.
test_pipeline_validate_and_save_check_a_shared_owner_against_the_box() {
  _sh_ws || return 1
  local out rc=0 before
  out="$(_pl 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "gadget.yaml: valid - 4 steps (implement > review > qa > land)" || return 1
  assert_contains "$out" "widget.yaml: valid - 4 steps (implement > review > qa > land)" || return 1
  assert_eq "$(_pl widget --json | jq -c '[.[0].pipeline.steps[] | .owner]')" '["product-agent","shared:reviewer","shared:qa",null]' || return 1
  out="$(_pl_save gadget --file "$T/.cel/pipelines/gadget.yaml" --check 2>&1)" || { echo "$out"; return 1; }
  printf '%s\n' 'version: 1' 'agents:' '  - {name: reviewer, kind: reviewer}' >"$B"
  out="$(_pl 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "widget.yaml: steps.qa.owner: \"shared:qa\" is not a shared agent of this box (declared in $B: reviewer)" || return 1
  assert_contains "$out" "gadget.yaml: steps.qa.owner: \"shared:qa\" is not a shared agent of this box" || return 1
  before="$(cat "$T/.cel/pipelines/gadget.yaml")"
  sed 's/budget_usd: 5/budget_usd: 6/' "$T/.cel/pipelines/gadget.yaml" >"$T/six.yaml"
  rc=0; out="$(_pl_save gadget --file "$T/six.yaml" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "steps.qa.owner: \"shared:qa\" is not a shared agent of this box" || return 1
  assert_eq "$(cat "$T/.cel/pipelines/gadget.yaml")" "$before"
}

# A run is read by its pipeline's own rules, never against the box: a run
# started while the box declared its shared agents still shows once the box
# drops them - while a new run is refused.
test_pipeline_a_run_with_a_shared_step_reads_after_the_box_drops_its_agent() {
  _sh_ws || return 1
  local out rc=0 id
  out="$(_run start widget --request "Add a widget" 2>&1)" || { echo "$out"; return 1; }
  id="$(ls "$T/.cel/runs/widget")"
  rm "$B"
  assert_eq "$(_run show widget "$id" --json | jq -c '[.status, .at]')" '["new","implement"]' || return 1
  assert_contains "$(_run show widget "$id")" "review" || return 1
  rc=0; out="$(_run start widget --request "Add another" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "\"shared:reviewer\" is not a shared agent of this box (declared in $B: none)" || return 1
  assert_eq "$(ls "$T/.cel/runs/widget")" "$id"
}
