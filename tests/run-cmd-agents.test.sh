# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/run-cmd-helpers.sh"

# A directory an earlier launch left group-writable is tightened by the next
# launch - when it is this user's, not a symlink, and under the workspace's
# .cel/reviews - and the launch says so. A symlinked one is left alone.
test_reviewer_launch_tightens_its_existing_evidence_and_says_so() {
  _ws_pr_fixture
  mkdir -p "$T/.cel/reviews/pr-12" "$T/elsewhere"
  chmod 775 "$T/.cel/reviews" "$T/.cel/reviews/pr-12" "$T/elsewhere"
  printf 'old role\n' > "$T/.cel/reviews/pr-12/security.role-reviewer.md"; chmod 664 "$T/.cel/reviews/pr-12/security.role-reviewer.md"
  ln -s "$T/elsewhere" "$T/.cel/reviews/pr-12/linked.shots"
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "launch failed: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews")" 700 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews/pr-12")" 700 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews/pr-12/security.role-reviewer.md")" 600 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/elsewhere")" 775 || { echo "a symlink's target was changed"; rm -rf "$T"; return 1; }
  assert_contains "$out" "tightened review evidence $T/.cel/reviews/pr-12 from 0775 to 0700" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "left $T/.cel/reviews/pr-12/linked.shots as it is" || { rm -rf "$T"; return 1; }
  reviewer_checkout_release widget 12
  rm -rf "$T"
}

test_helper_launch_env_drops_secret_names_and_keeps_what_its_line_sets() {
  _ws
  local role line drop="CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID FOO_TOKEN MY_API_KEY DEPLOY_SECRET DB_PASSWORD SIGNING_KEY AWS_REGION OPENROUTER_BASE_URL GH_TOKEN GITHUB_TOKEN ANTHROPIC_API_KEY OPENAI_API_KEY github_token"
  local keep="OMP_GATEWAY_TOKEN CEL_SESSION_ID CEL_ROLE KEEP_ME"
  local -a GATEWAY_ENV=("OMP_GATEWAY_TOKEN=fixture-gateway" "CEL_SESSION_ID=fixture-session")
  local -a seeded=() n
  for n in $drop KEEP_ME; do seeded+=("$n=fixture-$n"); done
  # shellcheck disable=SC2086  # word lists on purpose
  _probe_runtime "$T/got" $drop $keep
  for role in reviewer member; do
    line="$(_run_launch_env "$role" "$T" /r.md "" pi)"
    rm -f "$T/got"
    env "${seeded[@]}" OMP_GATEWAY_TOKEN=fixture-inherited bash -c "$line $T/probe"
    local want=""
    for n in $drop; do want+="$n=<unset>;"; done
    want+="$(_expect_probe OMP_GATEWAY_TOKEN=fixture-gateway CEL_SESSION_ID=fixture-session "CEL_ROLE=$role" KEEP_ME=fixture-KEEP_ME)"
    assert_eq "$(cat "$T/got")" "$want" || { echo "role $role"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# Not gateway-routed: nothing on the line sets the gateway key, so one the
# pane happens to carry is an inherited secret like any other.
test_helper_launch_env_without_the_gateway_drops_an_inherited_gateway_token() {
  _ws
  _probe_runtime "$T/got" OMP_GATEWAY_TOKEN
  local line; line="$(_run_launch_env reviewer "$T" /r.md "" pi)"
  OMP_GATEWAY_TOKEN=fixture-inherited bash -c "$line $T/probe"
  assert_eq "$(cat "$T/got")" "OMP_GATEWAY_TOKEN=<unset>;"
  rm -rf "$T"
}

# A direct (non-gateway) profile authenticates with its provider's key, which
# lives in the pane's environment (env.local): that one name survives.
test_helper_launch_env_keeps_the_provider_key_its_profile_needs() {
  _ws
  _probe_runtime "$T/got" OPENROUTER_API_KEY ANTHROPIC_API_KEY
  local line; line="$(LAUNCH_ENV_KEEP=(OPENROUTER_API_KEY); _run_launch_env member "$T" /r.md "" pi)"
  OPENROUTER_API_KEY=fixture-or ANTHROPIC_API_KEY=fixture-an bash -c "$line $T/probe"
  assert_eq "$(cat "$T/got")" "OPENROUTER_API_KEY=fixture-or;ANTHROPIC_API_KEY=<unset>;"
  rm -rf "$T"
}

# The workspace's account routing injects GH_TOKEN on the line: that value is
# the one the helper gets, never the caller's.
test_helper_launch_env_keeps_the_workspace_account_token_not_the_callers() {
  _ws_gh_acct acct-b
  _probe_runtime "$T/got" GH_TOKEN GITHUB_TOKEN
  local line; line="$(_run_launch_env reviewer "$T" /r.md "" pi)"
  GH_TOKEN=fixture-caller GITHUB_TOKEN=fixture-caller bash -c "$line $T/probe"
  assert_eq "$(cat "$T/got")" "GH_TOKEN=tok-b;GITHUB_TOKEN=<unset>;"
  rm -rf "$T"
}

test_reviewer_launch_pins_its_git_environment() {
  _ws
  # shellcheck disable=SC2086
  _probe_runtime "$T/got" $_RV_GIT_PROBED
  local line n; local -a seeded=()
  for n in $_RV_GIT_PROBED; do seeded+=("$n=fixture-$n"); done
  line="$(_run_launch_env reviewer "$T" /r.md "" pi)"
  env "${seeded[@]}" bash -c "$line $T/probe"
  assert_eq "$(cat "$T/got")" "$(_expect_probe GIT_EXTERNAL_DIFF='<unset>' GIT_SSH='<unset>' GIT_SSH_COMMAND='<unset>' GIT_PROXY_COMMAND='<unset>' \
    GIT_EXEC_PATH='<unset>' GIT_DIR='<unset>' GIT_WORK_TREE='<unset>' GIT_NAMESPACE='<unset>' GIT_CONFIG_PARAMETERS='<unset>' GIT_CONFIG='<unset>' \
    GIT_PAGER=cat PAGER=cat GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=explicit \
    GIT_CONFIG_KEY_1=core.fsmonitor GIT_CONFIG_VALUE_1=false GIT_CONFIG_KEY_2=core.pager GIT_CONFIG_VALUE_2=cat)" || { rm -rf "$T"; return 1; }
  line="$(_run_launch_env member "$T" /r.md "" pi)"
  env "${seeded[@]}" bash -c "$line $T/probe"
  case "$(cat "$T/got")" in "GIT_EXTERNAL_DIFF=fixture-GIT_EXTERNAL_DIFF;"*) ;; *) echo "a member's git environment changed"; rm -rf "$T"; return 1;; esac
  rm -rf "$T"
}

# ...and that is what stops a committed bare-repository-shaped directory: a
# reviewer that cds into it and runs git reads none of its config.
test_reviewer_launch_refuses_a_committed_bare_repository() {
  _ws
  local R="$T/checkout" ran="$T/ran"
  git init -q "$R" && git -C "$R" config user.email fixture@example.invalid && git -C "$R" config user.name fixture
  git init -q --bare "$R/evil.git"
  git -C "$R/evil.git" config core.pager "touch $ran"
  git -C "$R/evil.git" config diff.external "touch $ran"
  : > "$R/evil.git/objects/.keep"; : > "$R/evil.git/refs/heads/.keep"
  git -C "$R" add -A && git -C "$R" commit -qm fixture || { rm -rf "$T"; return 1; }
  git -C "$R" ls-files --error-unmatch evil.git/config >/dev/null || { echo "the bare-shaped directory is not committed"; rm -rf "$T"; return 1; }
  cat > "$T/probe" <<EOF
#!/usr/bin/env bash
cd '$R/evil.git' && git config --get core.pager > '$T/got' 2>&1; git log -1 >> '$T/got' 2>&1; true
EOF
  chmod +x "$T/probe"
  # the hole: a plain shell reads the nested repository's config
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 bash -c "$T/probe"
  case "$(cat "$T/got")" in "touch $ran"*) ;; *) echo "fixture: the bare-shaped directory was not read as a repository: $(cat "$T/got")"; rm -rf "$T"; return 1;; esac
  # the reviewer's launch: git refuses it outright
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 bash -c "$(_run_launch_env reviewer "$T" /r.md "" pi) $T/probe"
  case "$(cat "$T/got")" in *"cannot use bare repository"*) ;; *) echo "a reviewer's git read the nested repository: $(cat "$T/got")"; rm -rf "$T"; return 1;; esac
  case "$(cat "$T/got")" in *"touch $ran"*) echo "a reviewer's git read the nested config"; rm -rf "$T"; return 1;; esac
  [ ! -e "$ran" ] || { echo "the nested repository's program ran"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The launch also names the reviewer's own checkout, the one place git -C may
# point (lib/guard.sh _guard_reviewer_git), and builds cargo OUTSIDE it, in
# one target folder its repo's reviewers share (_run_reviewer_cargo_target).
test_reviewer_launch_names_its_checkout() {
  _ws_pr_fixture
  _probe_runtime "$T/agent-env" CEL_REVIEW_CHECKOUT GIT_PAGER CARGO_TARGET_DIR
  local typed_prefix=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") typed_prefix="$4" ;;
      "agent start") bash -c "$typed_prefix $T/probe" ;;
      *) : ;;
    esac
  }
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  local co; co="$(reviewer_checkout_path widget 12)"
  assert_eq "$(cat "$T/agent-env")" "$(_expect_probe "CEL_REVIEW_CHECKOUT=$co" GIT_PAGER=cat "CARGO_TARGET_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/cel/target-review-widget")" \
    || { reviewer_checkout_release widget 12; _ws_gateway_clean; return 1; }
  case "${XDG_CACHE_HOME:-$HOME/.cache}/" in "$co"/*) echo "the cargo target is inside the checkout"; reviewer_checkout_release widget 12; _ws_gateway_clean; return 1 ;; esac
  reviewer_checkout_release widget 12
  _ws_gateway_clean
}

# The real launches, end to end through the line typed into the pane.
test_reviewer_launch_never_carries_the_callers_secrets_and_keeps_its_gateway_token() {
  _ws_pr_fixture
  # shellcheck disable=SC2086
  _probe_runtime "$T/agent-env" $_PROBED
  local typed_prefix=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") typed_prefix="$4" ;;
      "agent start") bash -c "$typed_prefix $T/probe" ;;
      *) : ;;
    esac
  }
  _caller_secrets
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  _caller_secrets_clean
  assert_eq "$(cat "$T/agent-env")" "$(_expect_probe "CLOUDFLARE_API_TOKEN=<unset>" "FOO_TOKEN=<unset>" "AWS_ACCESS_KEY_ID=<unset>" \
    OMP_GATEWAY_TOKEN=reviewer-test-api-key CEL_SESSION_ID=widget-pr-12-review)" \
    || { reviewer_checkout_release widget 12; _ws_gateway_clean; return 1; }
  case "$typed_prefix" in *fixture-*|*reviewer-test-api-key*) echo "a value reached the typed line"; reviewer_checkout_release widget 12; _ws_gateway_clean; return 1;; esac
  reviewer_checkout_release widget 12
  _ws_gateway_clean
}

test_reviewer_launch_is_refused_at_the_box_agent_budget() {
  _ws_pr_fixture
  export ROSTER; ROSTER="$(_roster_of 8 10)"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '%s\n' "$ROSTER" ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info"|"agent start") _fake_pane "$@" ;;
      *) : ;;
    esac
  }
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "reviewer started over the budget: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "box agent budget: 8 helper agents live, the limit is 8"
  ! grep -q "agent start" "$HERDR_LOG" || { echo "a reviewer process started over the budget"; rm -rf "$T"; return 1; }
  [ ! -e "$(reviewer_checkout_path widget 12)" ] || { echo "a checkout was made for a refused reviewer"; rm -rf "$T"; return 1; }
  # under the limit the same launch is admitted, ten product agents beside it
  ROSTER="$(_roster_of 7 10)"; : > "$HERDR_LOG"
  (cd "$T" && cmd_run reviewer --repo widget --pr 12) >/dev/null 2>&1
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review"
  reviewer_checkout_release widget 12
  rm -rf "$T"
}

test_plain_reviewer_starts_every_extra_reviewer_the_policy_requires() {
  _ws_pr_fixture; _ws_extra_policy
  export PR_FILES='[[{"filename":"lib/auth/login.ts","status":"modified"},{"filename":"README.md","status":"modified"}]]'
  gh() {
    case "$*" in
      *"pulls/12/files"*) printf '%s\n' "$PR_FILES" ;;
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "refused: $out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review --kind pi" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review-security --kind pi" || { rm -rf "$T"; return 1; }
  ! grep -q "agent start widget-pr-12-review-db-migra" "$HERDR_LOG" || { echo "started a reviewer no file asked for"; rm -rf "$T"; return 1; }
  assert_contains "$out" 'security reviewer for widget#12: review.extra: lib/auth/login.ts matches "lib/auth/**"' || { rm -rf "$T"; return 1; }
  reviewers_find "$T" widget 12 >/dev/null && reviewers_find "$T" widget 12 security >/dev/null \
    || { echo "the two reviewers are not both recorded"; rm -rf "$T"; return 1; }
  # asked again, both are reused: nothing new starts
  : > "$HERDR_LOG"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") reviewers_rows | jq -c '{result:{agents:[.[] | {name:.agent, pane_id:.pane, cwd:.checkout, agent_status:"idle"}]}}' ;;
      *) : ;;
    esac
  }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "reuse refused: $out"; rm -rf "$T"; return 1; }
  ! grep -q "agent start" "$HERDR_LOG" || { echo "a second call started another reviewer"; rm -rf "$T"; return 1; }
  assert_contains "$out" "security reviewer for widget#12 is already running" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_plain_reviewer_with_no_matching_path_starts_no_extra_one() {
  _ws_pr_fixture; _ws_extra_policy
  gh() {
    case "$*" in
      *"pulls/12/files"*) printf '%s\n' '[[{"filename":"docs/guide.md"}]]' ;;
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
  # a dry run asks the forge nothing and names what the policy could add
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"
  assert_contains "$out" "extra reviewers: review.extra may add db-migration, security" || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "refused: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^agent start' "$HERDR_LOG")" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$out" "no extra reviewer for widget#12: no file it touches matches review.extra (db-migration, security)"
  rm -rf "$T"
}

test_plain_reviewer_refuses_a_malformed_policy_before_starting_anything() {
  _ws_pr_fixture
  printf '  extra:\n    - focus: security\n      path: [lib/**]\n' >> "$T/workspace.yaml"
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a malformed policy started reviewers: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "unknown key(s) path"
  ! grep -q "agent start" "$HERDR_LOG" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ------------------------------------------- QA agents (--qa, review.extra kind: qa)
# A QA agent is an extra agent of its own kind: the pr-qa role (it uses the
# change, it does not read it), the qa focus pack, its own alias, checkout,
# role file and registry row, launched as a reviewer (CEL_ROLE=reviewer) and
# told the exact preview and verdict commands for its head.
test_qa_agent_gets_its_role_pack_alias_checkout_and_row() {
  _ws_pr_fixture
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --qa browser 2>&1)" \
    || { echo "qa agent refused: $out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-qa-browser --kind pi" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^agent start' "$HERDR_LOG")" 1 || { echo "--qa started more than its own agent"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "CEL_INBOX_ME=widget-pr-12-qa-browser" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "CEL_ROLE=reviewer" || { rm -rf "$T"; return 1; }
  local body; body="$(cat "$T/.cel/reviews/pr-12/qa-browser.role-reviewer.md")" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "You do not review the code" || { echo "not the pr-qa role"; rm -rf "$T"; return 1; }
  assert_contains "$body" "# qa focus: browser" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "cel serve preview widget#12 --qa browser --head $HEAD_SHA" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "--by widget-pr-12-qa-browser --qa browser" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "<approved|changes|blocked>" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "--evidence" || { rm -rf "$T"; return 1; }
  local row; row="$(reviewers_find "$T" widget 12 browser qa)" || { echo "no row for the qa agent"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.agent, .kind, .focus] | join(" ")' <<<"$row")" "widget-pr-12-qa-browser qa browser" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .checkout <<<"$row")" "$T/reviews/widget-pr-12-qa-browser" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$T/reviews/widget-pr-12-qa-browser" rev-parse HEAD)" "$HEAD_SHA" || { rm -rf "$T"; return 1; }
  # neither the plain reviewer's slot nor a review extra's
  assert_fails reviewers_find "$T" widget 12 || { rm -rf "$T"; return 1; }
  assert_fails reviewers_find "$T" widget 12 browser || { rm -rf "$T"; return 1; }
  # its release stops its preview and removes its checkout
  preview_qa_stop() { printf 'qa-preview-stop %s\n' "$*" >> "$HERDR_LOG"; }
  reviewer_checkout_release widget 12 "" browser qa
  [ ! -e "$T/reviews/widget-pr-12-qa-browser" ] || { echo "the qa checkout outlived its release"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "qa-preview-stop widget 12 browser" || { echo "release left the qa preview running"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_qa_agent_flags_are_refused_where_they_do_not_belong() {
  _ws_pr_fixture
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --qa security 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a reviewer pack launched as qa: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no qa focus 'security' - have: browser exploratory mobile-device" || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --qa browser --focus security 2>&1)" \
    && { echo "--qa and --focus together launched"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--focus and --qa name two different agents" || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --qa browser --dry-run 2>&1)" \
    && { echo "--qa accepted for an orchestrator"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--qa names a PR's QA agent" || { rm -rf "$T"; return 1; }
  ! grep -q "agent start" "$HERDR_LOG" || { rm -rf "$T"; return 1; }
  # a QA agent is a helper like any reviewer: counted, and held at the budget
  export ROSTER; ROSTER="$(_roster_of 7 | jq -c '.result.agents += [{name:"gizmo-pr-3-qa-browser", pane_id:"w4:p1", cwd:"/elsewhere", agent_status:"idle"}]')"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in "agent list") printf '%s\n' "$ROSTER" ;; *) : ;; esac
  }
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --qa browser 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "qa agent started over the budget: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "box agent budget: 8 helper agents live, the limit is 8" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE POLICY STARTS QA AGENTS TOO: a plain `cel agent start reviewer` on a PR that
# touches UI paths starts the plain reviewer and the QA agent, says why, and
# reuses both when asked again.
test_plain_reviewer_starts_the_qa_agents_the_ui_paths_require() {
  _ws_pr_fixture
  cat >> "$T/workspace.yaml" <<'YAML'
  extra:
    - kind: qa
      focus: browser
      paths: ['web/**', '**/*.tsx', '**/*.css']
    - focus: security
      paths: ['lib/auth/**']
YAML
  gh() {
    case "$*" in
      *"pulls/12/files"*) printf '%s\n' '[[{"filename":"src/Login.tsx","status":"modified"},{"filename":"README.md","status":"modified"}]]' ;;
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"
  assert_contains "$out" "extra reviewers: review.extra may add qa browser, security" || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "refused: $out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review --kind pi" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-qa-browser --kind pi" || { rm -rf "$T"; return 1; }
  ! grep -q "agent start widget-pr-12-review-security" "$HERDR_LOG" || { echo "started a reviewer no file asked for"; rm -rf "$T"; return 1; }
  assert_contains "$out" 'browser QA agent for widget#12: review.extra: src/Login.tsx matches "**/*.tsx"' || { rm -rf "$T"; return 1; }
  reviewers_find "$T" widget 12 >/dev/null && reviewers_find "$T" widget 12 browser qa >/dev/null \
    || { echo "the reviewer and the qa agent are not both recorded"; rm -rf "$T"; return 1; }
  : > "$HERDR_LOG"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") reviewers_rows | jq -c '{result:{agents:[.[] | {name:.agent, pane_id:.pane, cwd:.checkout, agent_status:"idle"}]}}' ;;
      *) : ;;
    esac
  }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "reuse refused: $out"; rm -rf "$T"; return 1; }
  ! grep -q "agent start" "$HERDR_LOG" || { echo "a second call started another agent"; rm -rf "$T"; return 1; }
  assert_contains "$out" "browser QA agent for widget#12 is already running" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ITS MODEL: role_profiles.qa, else role_profiles.reviewer, else review.model.
test_qa_agent_model_is_role_profiles_qa_else_reviewer() {
  _ws_pr_fixture
  cat >> "$T/workspace.yaml" <<'YAML'
worker_profiles:
  rv: { runtime: pi, model: claude-sonnet-5-5 }
  qa-eyes: { runtime: pi, model: claude-sonnet-4-6 }
role_profiles:
  reviewer: rv
  qa: qa-eyes
YAML
  local out
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --qa browser --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "claude-sonnet-4-6" || { echo "qa did not take role_profiles.qa"; rm -rf "$T"; return 1; }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --focus security --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "claude-sonnet-5-5" || { echo "a focus reviewer took the qa binding"; rm -rf "$T"; return 1; }
  yq -y -i 'del(.role_profiles.qa)' "$T/workspace.yaml"
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --qa browser --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "claude-sonnet-5-5" || { echo "qa did not fall back to role_profiles.reviewer"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_member_retire_closes_the_proven_pane() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  local out rc=0
  out="$(member_retire "$T" login "$ALIAS" 2>&1)" || rc=$?
  assert_eq "$rc" 0
  assert_contains "$(cat "$HERDR_LOG")" "pane close w1:p9"
  # already gone is not an error
  rc=0; member_retire "$T" login "$ALIAS" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0
  rm -rf "$T"
}

test_member_retire_refuses_an_unproven_pane() {
  local env
  for env in "CEL_TEAM_MEMBER=widget-login-qa" "CEL_TEAM=other"; do
    _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder" "$env"
    local out rc=0
    out="$(member_retire "$T" login "$ALIAS" 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
    assert_contains "$out" "cannot be proven"
    ! grep -q "pane close" "$HERDR_LOG" || { echo "closed an unproven pane ($env)"; rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
  # a reviewer's process in that pane is not the member either
  _retire_fixture CEL_ROLE=reviewer CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  assert_eq "$(member_retire "$T" login "$ALIAS" >/dev/null 2>&1; echo $?)" 1
  rm -rf "$T"
}

test_member_retire_keeps_an_unpushed_worktree_and_removes_a_pushed_one() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  local wt="$TD/wt/$ALIAS" out g=(git -c user.email=t@t -c user.name=t)
  git -C "$T/repos/widget" worktree add -q -b team/login/builder "$wt" "$BASE_SHA"
  "${g[@]}" -C "$wt" commit -q --allow-empty -m 'member work'
  out="$(member_retire "$T" login "$ALIAS" 2>&1)"
  assert_contains "$out" "kept worktree $wt (1 commit(s) origin does not have)"
  [ -d "$wt" ] || { echo "an unpushed worktree was removed"; rm -rf "$T"; return 1; }
  git -C "$wt" push -q origin team/login/builder 2>/dev/null
  printf 'scratch\n' > "$wt/dirty.txt"
  out="$(member_retire "$T" login "$ALIAS" 2>&1)"
  assert_contains "$out" "uncommitted changes"
  rm -f "$wt/dirty.txt"
  out="$(member_retire "$T" login "$ALIAS" 2>&1)"
  [ ! -e "$wt" ] || { echo "a clean pushed worktree was kept: $out"; rm -rf "$T"; return 1; }
  ! git -C "$T/repos/widget" show-ref --verify -q refs/heads/team/login/builder \
    || { echo "the pushed local branch was kept"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A launch that failed after its worktree was cut leaves a checkout at the
# base with nothing origin lacks: retiring it removes the worktree AND the
# branch, so a relaunch is not refused for "branch exists".
test_member_retire_cleans_a_worktree_still_at_its_base() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  printf '[]' > "$T/started.json"
  local wt="$TD/wt/$ALIAS" out
  git -C "$T/repos/widget" worktree add -q -b team/login/builder "$wt" "$BASE_SHA"
  out="$(member_retire "$T" login "$ALIAS" 2>&1)"
  [ ! -e "$wt" ] || { echo "a worktree at its base was kept: $out"; rm -rf "$T"; return 1; }
  ! git -C "$T/repos/widget" show-ref --verify -q refs/heads/team/login/builder \
    || { echo "the base-only branch was kept"; rm -rf "$T"; return 1; }
  _team_token; jq '.members[0].state = "reserved"' "$TD/team.json" > "$TD/t" && mv "$TD/t" "$TD/team.json"
  _team_fixture_herdr
  local rc=0; _member_run >/dev/null || rc=$?
  assert_eq "$rc" 0
  rm -rf "$T"
}

test_member_retire_keep_never_touches_the_worktree() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  local wt="$TD/wt/$ALIAS" out rc=0
  git -C "$T/repos/widget" worktree add -q -b team/login/builder "$wt" "$BASE_SHA"
  out="$(member_retire "$T" login "$ALIAS" --keep 2>&1)" || rc=$?
  assert_eq "$rc" 0
  assert_contains "$(cat "$HERDR_LOG")" "pane close w1:p9"
  assert_contains "$out" "kept worktree $wt (--keep)"
  [ -d "$wt" ] || { echo "--keep removed the worktree"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_member_retire_refuses_when_the_inventory_is_unreadable() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  herdr() { printf '%s\n' "$*" >> "$HERDR_LOG"; return 1; }
  local out rc=0
  out="$(member_retire "$T" login "$ALIAS" 2>&1)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "unreadable"
  rm -rf "$T"
}

# A plain `cel agent start reviewer` of a PR whose product has a repo
# reviewer queues the PR at its head as one of its jobs, naming the agent
# that asked - and opens no pane and writes no reviewer row.
test_repo_reviewer_takes_the_plain_review_queued_with_its_author_and_no_pane() {
  _ws_pr_fixture; _repo_reviewer_pipeline "$T"
  local out rc=0 ev="$T/.cel/recurring/widget/review/events.jsonl"
  out="$(cd "$T" && CEL_ROLE=solo CEL_INBOX_ME=widget-lane _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "queued widget#12@$HEAD_SHA for widget-job-review" || { _ws_gateway_clean; return 1; }
  ! grep -qE '^(tab create|agent start)' "$HERDR_LOG" || { echo "a pane was opened for the PR: $(cat "$HERDR_LOG")"; _ws_gateway_clean; return 1; }
  assert_eq "$(reviewers_rows | jq length)" 0 || { _ws_gateway_clean; return 1; }
  assert_eq "$(jq -c 'select(.event == "queued") | [.key, .author, .base]' "$ev")" "[\"widget#12@$HEAD_SHA\",\"widget-lane\",\"main\"]" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A product with no repo reviewer - its pipeline's recurring job is a lane -
# still gets the PR's own reviewer pane, recorded as before.
test_repo_reviewer_absent_the_plain_review_opens_its_own_pane() {
  _ws_pr_fixture; _repo_reviewer_pipeline "$T" solo
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null 2>&1 || { echo "the PR's own reviewer did not start"; _ws_gateway_clean; return 1; }
  grep -q '^tab create' "$HERDR_LOG" || { echo "no pane opened"; _ws_gateway_clean; return 1; }
  assert_eq "$(reviewers_find "$T" widget 12 | jq -r .agent)" widget-pr-12-review || { _ws_gateway_clean; return 1; }
  [ ! -e "$T/.cel/recurring/widget/review/events.jsonl" ] || { echo "a job was queued"; _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A PR whose own reviewer is still live keeps it: no session of the repo
# reviewer may read that reviewer's mailbox beside it.
test_repo_reviewer_leaves_a_pr_to_its_own_live_reviewer() {
  _ws_review; _reviewers_fixture; _repo_reviewer_pipeline "$T"
  _run_stub_roster "$T/repos/widget" widget-pr-12-review
  reviewers_record "$T" widget 12 wQ:p1 widget-pr-12-review
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"
  assert_contains "$out" "reusing it" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" wQ:p1 || { rm -rf "$T"; return 1; }
  ! printf '%s' "$out" | grep -q 'would be queued' || { echo "queued beside a live reviewer: $out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# `--job` starts only the review its job record is launching: another PR's,
# or none, is refused; and so is one whose PR's own reviewer is live.
test_repo_reviewer_job_launch_refuses_another_pr_none_and_a_live_own_reviewer() {
  _ws_review; _reviewers_fixture; _repo_reviewer_pipeline "$T"
  local out rc=0 sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --job review --dry-run 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "started with no job launching: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "it is launching none" || { rm -rf "$T"; return 1; }
  _repo_reviewer_launching "$T" "widget#7@$sha"
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --job review --dry-run 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "started another PR's review: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "is launching widget#7@$sha, not widget#12" || { rm -rf "$T"; return 1; }
  _repo_reviewer_launching "$T" "widget#12@$sha"
  _run_stub_roster "$T/repos/widget" widget-pr-12-review
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --job review 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "started beside the PR's own reviewer: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "own reviewer widget-pr-12-review is live" || { rm -rf "$T"; return 1; }
  [ ! -e "$T/.cel/solo/widget/lane-job-review/review" ] || { echo "a checkout was made"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# What a review's screen matches (lib/pipeline.sh pipeline_job_reviewed):
# each line of its PR's diff and of the mail its review alias sent since it
# started - its findings - and nobody else's mail, nor its own from before.
test_repo_reviewer_screen_text_holds_its_diff_and_the_findings_it_mailed() {
  _ws
  local g=(git -c user.email=t@t -c user.name=t) o="$T/origin" head out
  mkdir -p "$o" && git -C "$o" init -q -b main
  printf 'base\n' >"$o/a.txt" && git -C "$o" add a.txt && "${g[@]}" -C "$o" commit -q -m base
  git -C "$o" checkout -q -b change
  printf 'base\nthe one line this change adds to a.txt\n' >"$o/a.txt" && "${g[@]}" -C "$o" commit -q -am change
  head="$(git -C "$o" rev-parse HEAD)"; git -C "$o" checkout -q main
  rm -rf "$T/repos/widget"; git clone -q "$o" "$T/repos/widget"
  export CEL_INBOX_DIR="$T/inbox"; mkdir -p "$CEL_INBOX_DIR"
  {
    jq -cn '{id:"1", ts:"2099-01-01T00:00:00Z", to:"widget-orch", from:"widget-pr-12-review", kind:"status", message:"finding: the retry loop in a.txt never backs off"}'
    jq -cn '{id:"2", ts:"2099-01-01T00:00:01Z", to:"widget-orch", from:"widget-pr-13-review", kind:"status", message:"another PR finding that must not count here"}'
    jq -cn '{id:"3", ts:"1970-01-01T00:00:01Z", to:"widget-orch", from:"widget-pr-12-review", kind:"status", message:"an older finding from before this review began"}'
  } >"$CEL_INBOX_DIR/$(ws_name "$T").jsonl"
  out="$( . "$CEL_ROOT/lib/pipeline.sh" && pipeline_job_reviewed "$T" widget 12 "$head" main 1000 )" \
    || { echo "no text: $out"; unset CEL_INBOX_DIR; rm -rf "$T"; return 1; }
  assert_eq "$(jq -c '.text' <<<"$out")" '["the one line this change adds to a.txt","finding: the retry loop in a.txt never backs off"]' \
    || { unset CEL_INBOX_DIR; rm -rf "$T"; return 1; }
  unset CEL_INBOX_DIR; rm -rf "$T"
}

# Applied: the pool's model, the gateway's URL and the key as a substitution.
test_claude_gateway_launch_names_the_pool_model_and_the_gateway_env() {
  _claude_gw_ws; _pools_apply
  local out; out="$(_claude_launch gcl)"
  assert_contains "$out" "--model work/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "\"ANTHROPIC_BASE_URL\":\"http://127.0.0.1:8319\"" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q '"ANTHROPIC_BASE_URL":"http://127.0.0.1:8317"' <<<"$out" || { echo "an applied launch still names the gateway: $out"; _pools_clean; return 1; }
  assert_contains "$out" "\"ANTHROPIC_AUTH_TOKEN\":\"\"" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q 'ompgw-claude' <<<"$out" || { echo "a claude launch used the pi route: $out"; _pools_clean; return 1; }
  _pools_clean
}

# THE MODEL ON THE RECEIPT IS THE ONE THE AGENT RUNS ON, once pools apply, on each runtime: its words may name no pool, and an
# apply that judged it by them would list it for a restart it does not need. Before pools apply a pi or omp launch hands Rex
# nothing, and its words are the ones it always had.
test_a_launch_hands_rex_the_pooled_model_it_runs_on_once_pools_apply() {
  _pools_ws; _pools_config
  _rex_preflight() { :; }
  gateway_omp_models_write() { :; }; gateway_omp_registered() { :; } # omp's own model catalog is not what this is about
  _rex_launch() { printf '%s %s\n' "${_REX_GATEWAY_MODEL:-none}" "$(sed -n 's/.*--model \([^ ]*\).*/\1/p' <<<"${*:6}")" > "$T/handed"; _REX_PANE=rex/s1/b1; }
  _handed() { # <profile> [launch words] -> "<the receipt's model> <the runtime's --model>"
    : > "$T/handed"
    (cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --profile "$1" --session-backend rex --fresh "${@:2}" >"$T/out" 2>&1) || cat "$T/out"
    cat "$T/handed"
  }
  local fail=0 want got
  _is() { want="$1"; shift; got="$("$@")"; [ "$got" = "$want" ] || { printf '%s\n  wanted %s\n  got    %s\n' "$*" "$want" "$got"; fail=1; }; }
  _is "none ompgw-claude/claude-opus-5-5" _handed gpi
  _is "none celgw/omp/claude-opus-5-5" _handed gomp
  _pools_apply
  _is "ompgw-claude/work/claude-opus-5-5 ompgw-claude/work/claude-opus-5-5" _handed gpi
  _is "ompgw-claude/work/claude-opus-5-5 ompgw-claude/work/claude-opus-5-5" _handed gpi --model ompgw-claude/claude-opus-5-5
  _is "celgw/work/claude-opus-5-5 celgw/work/claude-opus-5-5" _handed gomp
  _is "celgw/work/claude-opus-5-5 celgw/work/claude-opus-5-5" _handed gomp --model celgw/claude-opus-5-5
  _is "celgw/personal/claude-opus-5-5 celgw/personal/claude-opus-5-5" _handed gomp --model celgw/personal/claude-opus-5-5
  _core() { : > "$T/handed"; (cd /tmp && CEL_CORE_DIR="$CORE" _cmd_run_in_subshell core --session-backend rex --fresh >"$T/out" 2>&1) || cat "$T/out"; cat "$T/handed"; }
  _is "celgw/work/claude-opus-5-6 celgw/work/claude-opus-5-6" _core
  _pools_clean
  return "$fail"
}

# Quota reads the actual launch, not a profile that might change afterwards.
test_claude_gateway_launch_hands_rex_the_resolved_model_for_quota() {
  _claude_gw_ws; _pools_apply
  _rex_preflight() { :; }
  _rex_launch() {
    printf '%s\n' "${_REX_GATEWAY_MODEL:-none}" > "$T/receipt-model"
    printf '%s\n' "${*:6}" > "$T/args"
    _REX_PANE=rex/s1/b1
  }
  local out
  out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --profile gcl --session-backend rex 2>&1)" \
    || { echo "$out"; _pools_clean; return 1; }
  assert_eq "$(cat "$T/receipt-model")" work/claude-opus-5-5 &&
    assert_contains "$(cat "$T/args")" '--model work/claude-opus-5-5' || { _pools_clean; return 1; }
  _pools_clean
}

# Before apply the bare id is what the gateway serves, exactly as today.
test_claude_gateway_launch_before_apply_keeps_the_bare_model() {
  _claude_gw_ws
  local out; out="$(_claude_launch gcl)"
  assert_contains "$out" "--model claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "\"ANTHROPIC_AUTH_TOKEN\":\"\"" || { _pools_clean; return 1; }
  ! grep -q 'work/claude' <<<"$out" || { echo "pool named before apply: $out"; _pools_clean; return 1; }
  _pools_clean
}

# Exactly one --settings, the static hooks unchanged, the route's env
# inside it - and the aliases name the same pool, so none leaves it.
test_claude_gateway_settings_keep_the_three_hooks_and_carry_the_route_env() {
  _claude_gw_ws; _pools_apply
  local out; out="$(_claude_launch gcl)"
  [ "$(grep -o -- '--settings' <<<"$out" | wc -l)" -eq 1 ] || { echo "not exactly one --settings: $out"; _pools_clean; return 1; }
  local hook
  for hook in SessionStart UserPromptSubmit 'claude-session.sh watch' 'inbox-stop.sh'; do
    assert_contains "$out" "$hook" || { _pools_clean; return 1; }
  done
  assert_contains "$out" "ANTHROPIC_DEFAULT_OPUS_MODEL" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "work/claude-opus-5-6" || { _pools_clean; return 1; }
  assert_contains "$out" "ANTHROPIC_DEFAULT_HAIKU_MODEL" || { _pools_clean; return 1; }
  assert_contains "$out" "work/claude-haiku-5-5" || { _pools_clean; return 1; }
  assert_contains "$out" "ANTHROPIC_DEFAULT_FABLE_MODEL" || { _pools_clean; return 1; }
  assert_contains "$out" "x-session-id" || { _pools_clean; return 1; }
  _pools_clean
}

# A pool-spelled claude model is refused before apply, by name (as a reviewer's
# is): the gateway serves no pool yet.
test_claude_gateway_pool_spelled_model_is_refused_before_apply() {
  _claude_gw_ws
  local out rc=0
  out="$(_claude_launch gclspell)" || rc=$?
  [ "$rc" != 0 ] || { echo "a pool-spelled claude launch was admitted before apply: $out"; _pools_clean; return 1; }
  assert_contains "$out" "pools are not applied on this gateway yet" || { _pools_clean; return 1; }
  _pools_clean
}

# Fail closed: applied, a claude launch that resolves to no pool does not spawn.
test_claude_gateway_launch_without_a_pool_is_vetoed_once_applied() {
  _claude_gw_ws; _pools_apply
  sed -i '/default_pool:/d; /default_overflow:/d' "$CEL_CONFIG_FILE"
  local out rc=0
  out="$(_claude_launch gcl)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude launch with no pool was admitted: $out"; _pools_clean; return 1; }
  assert_contains "$out" " claude-opus-5-5 names no pool and gateway.default_pool is unset" || { printf "%s\n" "$out"; _pools_clean; return 1; }
  ! grep -q -- '--kind' <<<"$out" || { echo "a vetoed claude launch reached the pane"; _pools_clean; return 1; }
  _pools_clean
}

# A claude profile with no via: keeps today's launch exactly while the pools are
# set but not applied: no gateway words, the one static --settings argument. Once
# they apply its launch is refused - the box's own login belongs to no pool
# (test_a_claude_launch_without_via_is_refused_once_pools_apply).
test_claude_profile_without_via_is_byte_identical_until_pools_apply() {
  _claude_gw_ws
  local before after
  before="$(_claude_launch gcln)"
  ! grep -q -E 'ANTHROPIC_|ompgw|celgw' <<<"$before" || { echo "a non-gateway claude launch carries gateway words: $before"; _pools_clean; return 1; }
  [ "$(grep -o -- '--settings' <<<"$before" | wc -l)" -eq 1 ] || { echo "not exactly one --settings: $before"; _pools_clean; return 1; }
  assert_contains "$before" "--model claude-opus-5-5" || { _pools_clean; return 1; }
  _pools_apply
  after="$(_claude_launch gcln)" && { echo "a non-gateway claude launch was admitted once pools applied: $after"; _pools_clean; return 1; }
  assert_contains "$after" "profile gcln has no via: gateway" || { printf '%s\n' "$after"; _pools_clean; return 1; }
  _pools_clean
}

test_a_claude_launch_without_via_is_refused_once_pools_apply_and_names_the_fix() {
  _claude_gw_ws; _pools_apply
  local out rc=0
  out="$(_claude_launch gcln)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude launch on the box's own login was admitted once pools applied: $out"; _pools_clean; return 1; }
  assert_contains "$out" "cel agent start orchestrator: widget-orch would run claude on the box's own login: profile gcln has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "workspace alpha bills pool work (gateway.default_pool)" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_eq "$(tail -n 1 <<<"$out")" "Nothing was stopped, claimed, written or started. Fix: add \`via: gateway\` to profile gcln in $T/workspace.yaml, then run this again." \
    || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q -- '--kind' <<<"$out" || { echo "a refused launch printed a launch line: $out"; _pools_clean; return 1; }
  _pools_clean
}

test_a_claude_restart_without_via_is_refused_before_the_running_agent_is_stopped() {
  _claude_gw_ws; _pools_apply; _box_login_herdr
  local orig; orig="$(declare -f _run_orch_agent)"
  _run_orch_agent() { printf 'widget-orch\tw9:p1\tidle\t/s/orch.jsonl\tclaude\n'; }
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --profile gcln --restart 2>&1)" || rc=$?
  eval "$orig"; unset -f herdr
  [ "$rc" != 0 ] || { echo "a restart went ahead on the box's own login: $out"; _pools_clean; return 1; }
  assert_contains "$out" "profile gcln has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  [ ! -s "$T/herdr.log" ] || { echo "the running agent was touched: $(cat "$T/herdr.log")"; _pools_clean; return 1; }
  _pools_clean
}

test_a_claude_lane_without_via_is_refused_once_pools_apply() {
  _ws_products
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  ccl: { runtime: claude, model: claude-opus-5-5 }
YAML
  _pools_gateway; _pools_config; _pools_apply
  local out rc=0
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --profile ccl --dry-run 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude lane on the box's own login was admitted once pools applied: $out"; _pools_clean; return 1; }
  assert_contains "$out" "cel agent start solo: bundle-ui would run claude on the box's own login: profile ccl has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "workspace bundled bills pool work (gateway.default_pool)" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}

test_a_claude_team_member_without_via_is_refused_before_its_worktree_is_made() {
  _team_fixture builder
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  ccl: { runtime: claude, model: claude-opus-5-5 }
role_profiles:
  team-builder: ccl
YAML
  _pools_gateway; _pools_config; _pools_apply
  local out rc=0
  out="$(_member_run)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude member on the box's own login was admitted once pools applied: $out"; _pools_clean; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel agent start member: $ALIAS would run claude on the box's own login: profile ccl has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  [ ! -e "$TD/wt/$ALIAS" ] || { echo "a worktree was made for a refused member"; _pools_clean; return 1; }
  ! grep -q 'agent start' "$HERDR_LOG" || { echo "an agent started for a refused member"; _pools_clean; return 1; }
  _pools_clean
}

test_claude_binding_table_solo_check_and_launch_agree() { _binding_table solo; }

test_claude_binding_table_orchestrator_check_and_launch_agree() { _binding_table orchestrator; }

test_claude_binding_table_lead_check_and_launch_agree() { _binding_table lead; }

test_claude_binding_table_member_check_and_launch_agree() { _binding_table member; }

test_claude_binding_table_lane_check_and_launch_agree() { _binding_table lane; }

# A profile with no via: and an explicit gateway Claude model is the route the
# model names: once pools apply, each general launch path admits it (the refusal
# reads PROFILE_VIA, which the explicit model sets).
test_claude_explicit_gateway_model_is_admitted_without_via_on_each_launch() {
  local what out rc fails=""
  for what in orchestrator lead direct; do
    _ws_solo bundle; export CEL_REGISTRY="$T/registry.yaml"; registry_add bundled "$T" ""
    herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
    [ "$what" != lead ] || sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
    printf 'worker_profiles:\n  gcln: { runtime: claude, model: claude-opus-5-5 }\n' >>"$T/workspace.yaml"
    _pools_gateway; _pools_config; _pools_apply
    rc=0
    case "$what" in
      orchestrator) out="$(cd "$T" && cmd_run orchestrator --product bundle --profile gcln --model ompgw-claude/claude-opus-5-5 --dry-run 2>&1)" || rc=$? ;;
      lead) out="$(cd "$T" && cmd_run lead --product bundle --profile gcln --model ompgw-claude/claude-opus-5-5 --dry-run 2>&1)" || rc=$? ;;
      direct) out="$(cd "$T" && cmd_run --repo widget --profile gcln --model ompgw-claude/claude-opus-5-5 --dry-run 2>&1)" || rc=$? ;;
    esac
    grep -q "would run claude on the box's own login" <<<"$out" && fails+="$what: refused an explicit gateway model without via"$'\n'
    [ "$rc" = 0 ] || fails+="$what: rc $rc: $(tail -n 2 <<<"$out")"$'\n'
    _pools_clean
  done
  [ -z "$fails" ] || { printf '%s' "$fails"; return 1; }
}

# A team member's own gateway model (cel team add --model) takes the same route
# the general path gives it: its profile has no via:, and the member is admitted.
test_claude_member_explicit_gateway_model_is_admitted_without_via() {
  _team_fixture builder
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  ccl: { runtime: claude, model: claude-opus-5-5 }
role_profiles:
  team-builder: ccl
YAML
  jq --arg a "$ALIAS" '(.members[] | select(.alias == $a)).model = "ompgw-claude/claude-opus-5-5"' "$TD/team.json" > "$TD/t" && mv "$TD/t" "$TD/team.json"
  _pools_gateway; _pools_config; _pools_apply
  local out rc=0
  out="$(_member_run)" || rc=$?
  grep -q "would run claude on the box's own login" <<<"$out" && { echo "a member with an explicit gateway model was refused: $out"; _pools_clean; return 1; }
  [ "$rc" = 0 ] || { echo "the member launch failed (rc $rc): $out"; _pools_clean; return 1; }
  _pools_clean
}

# A MODEL ON THE LINE OF A CLAUDE CODE LAUNCH ON THE GATEWAY, once pools apply: an id or an alias that names no pool runs on the
# workspace's, as the profile's own model does, and Claude Code's aliases with it. Launched bare, the agent comes up and has
# every request refused. A reviewer is not in the table: it runs on pi whatever its profile says.
_claude_line_ws() { # a product with a lead and lanes, whose agents run Claude Code on the gateway
  _ws_solo bundle; export CEL_REGISTRY="$T/registry.yaml"; registry_add bundled "$T" ""
  herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
  sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
  printf 'worker_profiles:\n  gcl: { runtime: claude, model: claude-opus-5-5, via: gateway }\n  own: { runtime: claude, model: claude-opus-5-5 }\nrole_profiles:\n  solo: gcl\n' >>"$T/workspace.yaml"
  _pools_gateway; _pools_config
}
_claude_line() { # <orchestrator|lead|direct|lane> [launch words] -> "<its --model> <its opus alias>", or what it said
  local out rc=0
  case "$1" in
    lane) out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run "${@:2}" 2>&1)" || rc=$? ;;
    direct) out="$(cd "$T" && cmd_run --repo widget --profile gcl --dry-run "${@:2}" 2>&1)" || rc=$? ;;
    *) out="$(cd "$T" && cmd_run "$1" --product bundle --profile gcl --dry-run "${@:2}" 2>&1)" || rc=$? ;;
  esac
  [ "$rc" = 0 ] || { printf '%s\n' "$out"; return 0; }
  printf '%s %s\n' "$(grep -oE -- '--model [^ ]+' <<<"$out" | head -n 1 | cut -d' ' -f2)" \
    "$(grep -oE 'ANTHROPIC_DEFAULT_OPUS_MODEL[^,]*' <<<"$out" | head -n 1 | grep -oE '[a-z/]*claude-[a-z0-9-]*')"
}
_claude_line_is() { # <wanted> <role> [launch words]
  local got; got="$(_claude_line "${@:2}")"
  [ "$got" = "$1" ] || { printf '%s\n  wanted %s\n  got    %s\n' "${*:2}" "$1" "$got"; return 1; }
}

# In three tests: each line is a whole launch, about 3.4 s on the box, and all seventeen in one went past a CI runner's 120 s.
test_a_claude_gateway_launch_with_a_model_on_its_line_runs_on_its_workspaces_pool() {
  _claude_line_ws; _pools_apply
  local fail=0 what
  for what in orchestrator lead direct lane; do
    _claude_line_is "work/claude-opus-5-5 work/claude-opus-5-6" "$what" --model claude-opus-5-5 || fail=1
    _claude_line_is "work/claude-opus-5-6 work/claude-opus-5-6" "$what" --model opus || fail=1
  done
  _pools_clean
  return "$fail"
}

test_a_claude_gateway_launch_with_a_pools_model_on_its_line_runs_on_that_pool() {
  _claude_line_ws; _pools_apply
  local fail=0 what
  for what in orchestrator lead direct lane; do
    _claude_line_is "personal/claude-opus-5-5 personal/claude-opus-5-6" "$what" --model personal/claude-opus-5-5 || fail=1
  done
  # the gateway's own spelling, as pi and omp take it
  _claude_line_is "work/claude-opus-5-5 work/claude-opus-5-6" orchestrator --model ompgw-claude/claude-opus-5-5 || fail=1
  _pools_clean
  return "$fail"
}

test_a_claude_gateway_launch_keeps_a_long_context_mark_and_a_lanes_remembered_model() {
  _claude_line_ws; _pools_apply
  local fail=0 what d="$T/.cel/solo/bundle/lane-ui"
  # a model marked for the long context, by alias or by id
  _claude_line_is "work/claude-opus-5-6[1m] work/claude-opus-5-6" orchestrator --model 'opus[1m]' || fail=1
  _claude_line_is "work/claude-opus-5-5[1m] work/claude-opus-5-6" lane --model 'claude-opus-5-5[1m]' || fail=1
  # a lane's remembered model is not on its line
  mkdir -p "$d"
  for what in claude-opus-5-5 work/claude-opus-5-5; do
    jq -n --arg m "$what" '{runtime: "claude", model: $m}' > "$d/launch-model"
    _claude_line_is "work/claude-opus-5-5 work/claude-opus-5-6" lane || { echo "  remembered: $what"; fail=1; }
  done
  _pools_clean
  return "$fail"
}

test_a_claude_team_members_own_model_runs_on_its_workspaces_pool() {
  _team_fixture builder
  printf 'worker_profiles:\n  gcl: { runtime: claude, model: claude-opus-5-5, via: gateway }\nrole_profiles:\n  team-builder: gcl\n' >>"$T/workspace.yaml"
  jq --arg a "$ALIAS" '(.members[] | select(.alias == $a)).model = "opus"' "$TD/team.json" > "$TD/t" && mv "$TD/t" "$TD/team.json"
  _pools_gateway; _pools_config; _pools_apply
  local out; out="$(_member_run)" || { echo "the member launch failed: $out"; _pools_clean; return 1; }
  grep -q -- '--model work/claude-opus-5-6' "$HERDR_LOG" || { echo "the member was not started on its pool: $(grep -oE -- '--model [^ ]+' "$HERDR_LOG")"; _pools_clean; return 1; }
  _pools_clean
}

# A lane may name a pool only if this box has it and its workspace bills it; the refusal names the pool and why.
test_a_claude_lane_names_only_a_pool_its_workspace_may_bill() {
  _claude_line_ws; _pools_apply
  local fail=0 out
  out="$(_claude_line lane --model gone/claude-opus-5-5)"
  assert_contains "$out" "--model gone/claude-opus-5-5 is refused - 'gone' (named in the model) is no pool in gateway.pools (pools here: " || fail=1
  printf '  workspace_pools:\n    bundled: work\n' >>"$CEL_CONFIG_FILE"
  _claude_line_is "work/claude-opus-5-5 work/claude-opus-5-6" lane --model work/claude-opus-5-5 || fail=1
  out="$(_claude_line lane --model personal/claude-opus-5-5)"
  assert_contains "$out" "bundled's agents bill pool work (gateway.workspace_pools); this launch names personal (named in the model)" || fail=1
  for out in work/gpt-6 "work/claude-opus-5-5 x" work/work/claude-opus-5-5 '../claude-opus-5-5'; do
    assert_contains "$(_claude_line lane --model "$out")" "invalid explicit lane model for this runtime" || { echo "  model: $out"; fail=1; }
  done
  _pools_clean
  return "$fail"
}

# What Apply prints for such an agent is a line that starts it on an id the gateway serves, with nothing to add to it. One on
# the box's own login is not listed: the apply does not touch it, and no line would start it (pools --check names its profile).
test_the_restart_line_an_apply_prints_for_a_claude_agent_starts_it_on_a_served_id() {
  _claude_line_ws; _pools_apply
  local fail=0 name line list lanedir="$T/.cel/solo/bundle/lane-ui" lane='"agent","start","solo","--product","bundle","--lane","ui"'
  local start='"agent","start","orchestrator","--product","bundle"' lead='"agent","start","lead","--product","bundle"'
  local orch="$start,\"--profile\",\"gcl\"" own="$start,\"--profile\",\"own\""
  local -a words=()
  mkdir -p "$lanedir"; printf '{"runtime":"claude","model":"gone/claude-opus-5-5[1m]"}\n' > "$lanedir/launch-model"
  _gateway_box_rows() {
    jq -nc --arg w "$T" --arg d "$lanedir" "{agent: \"claude\", role: \"solo\", workspace: \$w} as \$r | (\$r + {name: \"bare\", relaunch: [$orch,\"--model\",\"claude-opus-5-5\"]}),
      (\$r + {name: \"alias\", gateway_model: \"opus\", relaunch: [$orch,\"--model\",\"opus\"]}), (\$r + {name: \"gone\", relaunch: [$orch,\"--model\",\"gone/claude-opus-5-5\"]}),
      (\$r + {name: \"route\", gateway_model: \"gone/claude-opus-5-5\", relaunch: [$own,\"--model\",\"ompgw-claude/gone/claude-opus-5-5\"]}),
      (\$r + {name: \"bound\", relaunch: [$start,\"--model\",\"opus\"]}), (\$r + {name: \"lead\", role: \"lead\", relaunch: [$lead,\"--model\",\"opus\"]}),
      (\$r + {name: \"own\", relaunch: [$own,\"--model\",\"claude-opus-5-5\"]}), (\$r + {name: \"unbound\", role: \"orchestrator\", relaunch: [$start,\"--model\",\"opus\"]}),
      (\$r + {name: \"core\", role: \"core\", relaunch: [\"agent\",\"start\",\"core\",\"--model\",\"claude-opus-5-5\"]}),
      (\$r + {name: \"lost\", workspace: \"\(\$w)/gone\", relaunch: [$start,\"--model\",\"opus\"]}),
      (\$r + {name: \"lane\", cwd: \$d, relaunch: [$lane]})"
  }
  list="$(_gateway_affected_compute '[{"pool":"work"},{"pool":"personal"}]'; printf '%s' "$_GWP_AFFECTED")"
  assert_eq "$(jq -r '[.agents[] | .restart as $r | .name + (if (.text | endswith($r)) then "" else " says more: " + .text end)] | join(" ")' <<<"$list")" "bare alias gone route bound lead lane" || fail=1
  # on the box's own login: own, unbound and core. Its workspace is gone, so nobody can say: lost
  # (the gateway's log and key are not there in this test either, which has lines of its own: only the agents' lines are asked here)
  assert_eq "$(jq -r '[.unread[] | select(.line | startswith("agent ")) | .text] | join("; ")' <<<"$list")" "cannot tell about agent lost: its model is not recorded" || fail=1
  while IFS=$'\t' read -r name line; do
    read -ra words <<<"$line"
    [ "${words[*]:0:3} ${words[-1]}" = "cel agent start --restart" ] || { echo "$name: not a restart line: $line"; fail=1; continue; }
    unset 'words[-1]'
    line="$(cd "$T" && cmd_run "${words[@]:3}" --dry-run 2>&1)" || { echo "$name: refused: $line"; fail=1; continue; }
    [[ "$line" == *"--model work/claude-opus-5-"* ]] || { echo "$name: started on $(grep -oE -- '--model [^ ]+' <<<"$line")"; fail=1; }
  done < <(jq -r '.agents[] | [.name, .restart] | @tsv' <<<"$list")
  _pools_clean
  return "$fail"
}

test_before_pools_apply_a_claude_launch_keeps_the_model_on_its_line_as_it_is() {
  _claude_line_ws
  local fail=0 what m
  for what in orchestrator lead direct lane; do
    for m in claude-opus-5-5 opus; do _claude_line_is "$m claude-opus-5-6" "$what" --model "$m" || fail=1; done
  done
  for m in work/claude-opus-5-5 'claude-opus-5-5[1m]'; do
    assert_contains "$(_claude_line lane --model "$m")" "invalid explicit lane model for this runtime" || { echo "  model: $m"; fail=1; }
  done
  _pools_clean
  return "$fail"
}

test_a_claude_sandbox_launch_without_via_is_refused_before_the_sandbox_is_made() {
  _claude_gw_ws; _pools_apply
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --profile gcln --sandbox local-docker --sandbox-models claude-opus-5-5 --dry-run 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude sandbox launch on the box's own login was admitted: $out"; _pools_clean; return 1; }
  assert_contains "$out" "would run claude in sandbox local-docker" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}

test_a_claude_launch_with_via_gateway_is_admitted_once_pools_apply_as_before() {
  _claude_gw_ws; _pools_apply
  local out rc=0
  out="$(_claude_launch gcl)" || rc=$?
  [ "$rc" = 0 ] || { echo "a gateway claude launch was refused once pools applied: $out"; _pools_clean; return 1; }
  assert_contains "$out" "--model work/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q "box's own login" <<<"$out" || { echo "a gateway launch named the box's login: $out"; _pools_clean; return 1; }
  _pools_clean
}

# A launch that names no profile runs the workspace's default runtime, which is
# claude when it says none (ws-alpha says claude): with pools applied that is the
# box's own login too, and the refusal says which role keys to bind.
test_a_claude_launch_with_no_profile_is_refused_once_pools_apply() {
  _claude_gw_ws; _pools_apply
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a profile-less claude launch was admitted once pools applied: $out"; _pools_clean; return 1; }
  assert_contains "$out" "widget-orch would run claude on the box's own login: it names no profile, and claude is the default runtime for orchestrator" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "bind a profile with via: gateway to it (role_profiles.solo or role_profiles.orchestrator) in $T/workspace.yaml" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}

# A direct launch of a product's repo is one of its product's agents: its dry run
# names the product's view. On main it named the workspace's view.
test_skills_view_a_direct_launch_of_a_repo_is_its_products_view() {
  _skv_fixture
  local out
  out="$(_skv_run direct-repo)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  # and its role file is the product's direct role file
  assert_contains "$out" "$T/.cel/products/bundle/role-direct.md" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A direct launch in a solo product's repo (its agent's pane beside the solo agent)
# names the product's view too.
test_skills_view_a_direct_launch_in_a_solo_product_is_its_products_view() {
  _skv_fixture; _skv_solo
  local out
  out="$(_skv_run direct-gadget)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

test_skills_view_the_solo_agent_and_its_lane_are_their_products_view() {
  _skv_fixture; _skv_solo
  local k out
  for k in orchestrator lane; do
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { echo "$k"; _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}

test_skills_view_a_products_lead_is_its_products_view() {
  _skv_fixture; _skv_solo; _skv_lead
  local out
  out="$(_skv_run lead)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

test_skills_view_a_pr_reviewer_qa_agent_and_extra_reviewer_are_their_products_view() {
  _skv_fixture
  local k out
  for k in reviewer reviewer-qa reviewer-focus; do
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { echo "$k"; _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}

test_skills_view_a_repo_reviewer_job_is_its_products_view() {
  _skv_fixture; _skv_records
  local out
  out="$(_skv_run reviewer-job)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

test_skills_view_a_shared_agents_job_and_its_qa_job_are_their_products_view() {
  _skv_fixture; _skv_records
  local k out
  for k in reviewer-shared reviewer-shared-qa; do
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { echo "$k"; _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}

test_skills_view_a_team_member_is_its_products_view() {
  _skv_member
  local out
  out="$(_skv_run member)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A launch that names a repo or a product the workspace does not have keeps the
# workspace's own set (fail closed): it names the workspace's view and no product's.
test_skills_view_a_launch_with_no_known_product_keeps_the_workspace_set() {
  _skv_fixture
  local out
  out="$(cd "$T" && cmd_run --repo nosuch --dry-run 2>&1)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/skills" || { _ws_gateway_clean; return 1; }
  assert_contains "$out" "$T/.cel/role-direct.md" || { _ws_gateway_clean; return 1; }
  out="$(cd "$T" && cmd_run --product nosuch --repo widget --dry-run 2>&1)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# --product names a product, and a --repo that product does not list is refused before
# anything starts: the product's skills would reach that repo's checkout. The refusal
# names the product's repos. A reviewer is its repo's product whatever --product says,
# so it is not refused here.
test_skills_view_a_product_refuses_a_repo_it_does_not_list() {
  _skv_fixture
  local k out
  for k in direct-mismatch orchestrator-mismatch lead-mismatch; do
    out="$(_skv_run "$k")" && { echo "$k launched under bundle: $out"; _ws_gateway_clean; return 1; }
    assert_contains "$out" "lone is not one of bundle's repos (widget, gadget)" \
      || { echo "$k: $out"; _ws_gateway_clean; return 1; }
  done
  # The same refusal for a real launch, which must start nothing: no agent, no pane.
  local log="$T/herdr.log"
  : > "$log"
  herdr() { printf '%s\n' "$*" >> "$log"; case "$1 $2" in "agent list") printf '{"result":{"agents":[]}}' ;; *) : ;; esac; }
  out="$(cd "$T" && _cmd_run_in_subshell --product bundle --repo lone 2>&1)" \
    && { echo "a real direct launch under bundle started: $out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "lone is not one of bundle's repos (widget, gadget)" \
    || { _ws_gateway_clean; return 1; }
  grep -Eq '^(agent|tab|pane) ' "$log" \
    && { echo "a refused launch reached herdr: $(cat "$log")"; _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# An undeclared repo named like a declared product, which that product does not list, is
# in no product: its direct launch and its reviewer get the workspace's set alone (not
# bundle's), and an orchestrator, which has no product to be the agent of, is refused.
test_skills_view_an_unlisted_repo_named_like_a_product_is_in_no_product() {
  _skv_fixture; _skv_repo bundle
  local out
  out="$(_skv_run direct-same-name)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/skills" || { echo "direct"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "$T/.cel/role-direct.md" || { _ws_gateway_clean; return 1; }
  out="$(_skv_run reviewer-same-name)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/skills" || { echo "reviewer"; _ws_gateway_clean; return 1; }
  out="$(_skv_run orchestrator-same-name)" && { echo "an orchestrator for bundle's name launched: $out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "bundle is in no product" || { echo "$out"; _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A matching --product and --repo still launches with the product's view.
test_skills_view_a_matching_product_and_repo_keeps_the_products_view() {
  _skv_fixture; _skv_solo
  local k out
  for k in direct-matching orchestrator-matching; do
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { echo "$k"; _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}

# A repo no declared product lists is its own implicit product: its launch names that
# product's view (lone's own skill). Unchanged by the product rules.
test_skills_view_an_unlisted_repo_is_its_own_implicit_product() {
  _skv_fixture
  local out
  out="$(_skv_run direct-lone)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/lone/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A workspace with no products: each repo is its own implicit product with no skills of
# its own, so its launch names the workspace's set. Unchanged by the product rules.
test_skills_view_a_workspace_with_no_declared_products_names_its_own_set() {
  _ws
  _skv_skill "$T/skills/ws-shared" ws-shared
  ws_link_vendored_skills "$T" >/dev/null 2>&1
  local out
  out="$(cd "$T" && cmd_run --repo widget --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "$T/.cel/skills" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "$T/.cel/role-direct.md" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A declared product that lists no repos owns the repo named after it (ws_product_repos):
# that is its own repo, so its launch names its view. The line the same-name rule keeps.
test_skills_view_a_product_that_lists_no_repos_owns_the_repo_named_after_it() {
  _skv_fixture; _skv_repo alpha
  sed -i 's/^products:$/products:\n  - name: alpha/' "$T/workspace.yaml"
  _skv_skill "$T/.cel/products/alpha/skills/alpha-only" alpha-only
  ws_link_vendored_skills "$T" >/dev/null 2>&1
  local out
  out="$(_skv_run direct-alpha)" || { echo "$out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "$T/.cel/products/alpha/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A one-time step's agent (pipeline_launch: a lane of its product's solo agent, which
# the step's run starts) names its product's view.
test_skills_view_a_one_time_steps_solo_worker_is_its_products_view() {
  _skv_fixture; _skv_solo
  local out
  out="$( . "$CEL_ROOT/lib/pipeline.sh" && pipeline_launch "$T" bundle step "" "" --dry-run 2>&1 )" \
    || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

test_a_claude_code_launch_writes_the_class_models_into_its_subagent_env_in_its_pool() {
  _claude_gw_ws; _pools_apply; _classes_config
  local out; out="$(_claude_launch gcl)"
  assert_contains "$out" "CLAUDE_CODE_SUBAGENT_MODEL" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "work/claude-sonnet-5-5" || { _pools_clean; return 1; }
  # scouting is the haiku alias's model, still in the pool
  assert_contains "$out" "ANTHROPIC_DEFAULT_HAIKU_MODEL" || { _pools_clean; return 1; }
  ! grep -q 'celgw\|[^/]claude-haiku-5-5' <<<"$(grep -o 'ANTHROPIC_DEFAULT_HAIKU_MODEL[^,}]*' <<<"$out")" || { echo "haiku alias left the pool"; _pools_clean; return 1; }
  # the small fast model runs on what the haiku alias runs on, the scout class's model in the pool (b320 a4)
  assert_contains "$(grep -o 'ANTHROPIC_SMALL_FAST_MODEL[^,}]*' <<<"$out")" 'work/claude-haiku-5-5' || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}

# A PI STEP IN A SANDBOX, ONE TABLE OF SPELLINGS (b320 a2): the proxy is the only way out of a sandbox, and a model that reaches the gateway
# (a bare claude id, anthropic/, ompgw-claude/, or a profile with via: gateway) goes on its workspace's pool once pools apply, since its
# sandbox names the model the proxy serves. A model of another provider keeps the launch origin/main makes, before and after an apply.
# Before an apply nothing changes for any row.
test_a_pi_step_in_a_sandbox_goes_on_its_workspaces_pool_only_when_its_model_reaches_the_gateway() {
  _pools_ws; _pools_config
  # spelling|whether the gateway serves it (the pool goes on it once pools apply)
  local rows=(
    "claude-opus-5-5|gw"
    "anthropic/claude-opus-5-5|gw"
    "ompgw-claude/claude-opus-5-5|gw"
    "openrouter/anthropic/claude-opus-5-5|other"
    "google/gemini-3|other"
    "openai-codex/gpt-6-sol|other"
    "gpt-6-sol|other"
  )
  local r i=0 spelling kind prof out models before after
  {
    printf 'profiles:\n'
    for r in "${rows[@]}"; do i=$((i + 1)); printf '  pi-%d: { runtime: pi, model: %s }\n' "$i" "${r%%|*}"; done
    # these name a pool themselves, which means something only once pools apply; this workspace is mapped to none, so the name wins
    printf '  pi-work: { runtime: pi, model: ompgw-claude/work/claude-opus-5-5 }\n  pi-personal: { runtime: pi, model: ompgw-claude/personal/claude-opus-5-5 }\n'
  } >>"$T/workspace.yaml"
  # the dry run asks rex for its sessions: a stub answers, as the fence requires
  mkdir -p "$T/bin"; printf '#!/bin/sh\ncase "$*" in *"ls --json"*) echo %s ;; *) exit 0 ;; esac\n' "'{\"sessions\":[]}'" >"$T/bin/rex"
  chmod +x "$T/bin/rex"; export CEL_REX_BIN="$T/bin/rex"
  local bad=""
  i=0
  for r in "${rows[@]}"; do
    i=$((i + 1)); spelling="${r%%|*}"; kind="${r##*|}"; prof="pi-$i"
    before="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_launch "$T" widget step "$prof" local-docker --dry-run 2>&1)" \
      || { echo "$before"; _pools_clean; return 1; }
    models="$(grep -o -- '--models [^ ]*' <<<"$before" | head -1 | cut -d' ' -f2)"
    [ "$models" = "${spelling##*/}" ] || bad="$bad [$spelling before: $models]"
  done
  _pools_apply
  i=0
  for r in "${rows[@]}"; do
    i=$((i + 1)); spelling="${r%%|*}"; kind="${r##*|}"; prof="pi-$i"
    after="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_launch "$T" widget step "$prof" local-docker --dry-run 2>&1)" \
      || { echo "$after"; _pools_clean; return 1; }
    models="$(grep -o -- '--models [^ ]*' <<<"$after" | head -1 | cut -d' ' -f2)"
    if [ "$kind" = gw ]; then want="work/${spelling##*/}"; else want="${spelling##*/}"; fi
    [ "$models" = "$want" ] || bad="$bad [$spelling after: $models, want $want]"
  done
  for want in work personal; do
    after="$(. "$CEL_ROOT/lib/pipeline.sh" && pipeline_launch "$T" widget step "pi-$want" local-docker --dry-run 2>&1)" || bad="$bad [pool $want in the model: $after]"
    models="$(grep -o -- '--models [^ ]*' <<<"$after" | head -1 | cut -d' ' -f2)"
    [ "$models" = "$want/claude-opus-5-5" ] || bad="$bad [pool $want in the model: $models]"
  done
  # THE LANE REMEMBERS A --model, so the pipeline passes none: a job's lane launched after an apply must start again after an undo, or
  # when its profile names another model
  mkdir -p "$T/fake/bin"; printf '#!/bin/sh\necho "ARGS $*"\n' >"$T/fake/bin/cel"; chmod +x "$T/fake/bin/cel"
  after="$(. "$CEL_ROOT/lib/pipeline.sh"; . "$CEL_ROOT/lib/gateway.sh"; . "$CEL_ROOT/lib/profiles.sh"; CEL_ROOT="$T/fake"; pipeline_launch "$T" widget job-nightly pi-2 local-docker --restart --fresh 2>&1)"
  [[ "$after" == *"--sandbox-models work/claude-opus-5-5"* ]] || bad="$bad [the job's line: $after]"
  [[ "$after" != *"--model "* ]] || bad="$bad [the job's line names a model that its lane would remember: $after]"
  unset CEL_REX_BIN
  _pools_clean
  [ -z "$bad" ] || { echo "wrong:$bad"; return 1; }
}

# A PLAIN CLAUDE ID IN THE OWNER'S FILE NAMES NO SUBAGENT MODEL THE POOL SERVES (b320 a4): with no routine class in the box's config, the
# launch's subagent model is blanked, so the file's value does not stand and subagents take the agent's own model, as without a file.
test_a_claude_code_launch_without_a_routine_class_blanks_the_subagent_model_in_its_settings() {
  _claude_gw_ws; _pools_apply; _classes_config
  sed -i '/alpha.routine/d' "$CEL_CONFIG_FILE"
  local out; out="$(_claude_launch gcl)"
  assert_contains "$out" 'CLAUDE_CODE_SUBAGENT_MODEL":""' || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q 'CLAUDE_CODE_SUBAGENT_MODEL":"[a-z]' <<<"$out" || { echo "a subagent model was named without a routine class: $out"; _pools_clean; return 1; }
  _pools_clean
}

# The verb: validated against the workspace's pool, owner only, nothing written when refused.
test_cel_subagents_set_refuses_a_model_the_pool_does_not_serve_and_names_the_class() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  local before out rc=0; before="$(cat "$CEL_CONFIG_FILE")"
  out="$(cmd_subagents set scout claude-nope-9 --json 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an unserved model was accepted"; _subagent_clean; return 1; }
  assert_contains "$out" "class scout" || { _subagent_clean; return 1; }
  assert_contains "$out" "does not serve claude-nope-9 in pool work, the pool of workspace alpha" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { echo "a refused set wrote"; _subagent_clean; return 1; }
  rc=0; out="$(cmd_subagents set nonsense claude-haiku-5-5 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "no task class named nonsense" || { _subagent_clean; return 1; }
  rc=0; out="$(cmd_subagents set scout gpt-5 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "not a Claude model id" || { _subagent_clean; return 1; }
  # a good default, then a workspace override, are written and read back
  cmd_subagents set scout claude-haiku-5-5 >/dev/null || { echo "a good default was refused"; _subagent_clean; return 1; }
  cmd_subagents set routine claude-sonnet-5-5 --ws alpha >/dev/null || { _subagent_clean; return 1; }
  assert_eq "$(cmd_subagents list --json | jq -c '[.default.scout, .workspaces[0].models.routine, .workspaces[0].overrides.routine]')" '["claude-haiku-5-5","claude-sonnet-5-5","claude-sonnet-5-5"]' || { _subagent_clean; return 1; }
  # check: a saved class naming a model a workspace's pool lacks is refused with the class named
  cmd_subagents check >"$T/chk" 2>&1 || { echo "a good config failed check: $(cat "$T/chk")"; _subagent_clean; return 1; }
  printf 'subagents:\n  alpha.plan: claude-nope-9\n' >>"$CEL_CONFIG_FILE"
  rc=0; out="$(cmd_subagents check 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "class plan: claude-nope-9" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
  _subagent_clean
}

test_cel_subagents_set_refuses_an_agent_and_writes_nothing() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  local before out role; before="$(cat "$CEL_CONFIG_FILE")"
  for role in solo orchestrator lead reviewer; do
    out="$(CEL_ROLE=$role cmd_subagents set scout claude-haiku-5-5 --json 2>&1)" && { echo "$role was allowed"; _subagent_clean; return 1; }
    assert_contains "$out" "an agent does not change subagent models" || { _subagent_clean; return 1; }
  done
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { _subagent_clean; return 1; }
  CEL_ROLE=solo cmd_subagents set scout claude-haiku-5-5 --check >/dev/null || { echo "--check refused"; _subagent_clean; return 1; }
  assert_contains "$(cmd_subagents spend)" "cannot be shown" || { _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
  _subagent_clean
}

test_cel_subagents_unset_takes_a_model_back_out_and_an_agent_cannot() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  cmd_subagents set scout claude-haiku-5-5 >/dev/null || { _subagent_clean; return 1; }
  cmd_subagents set routine claude-haiku-5-5 --ws alpha >/dev/null || { _subagent_clean; return 1; }
  cmd_subagents set plan claude-fable-5 >/dev/null || { _subagent_clean; return 1; }
  # an agent is refused and nothing changes
  local before out rc=0; before="$(cat "$CEL_CONFIG_FILE")"
  out="$(CEL_ROLE=solo cmd_subagents unset scout --json 2>&1)" && { echo "an agent unset a class"; _subagent_clean; return 1; }
  assert_contains "$out" "an agent does not change subagent models" || { _subagent_clean; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { _subagent_clean; return 1; }
  # the override goes: the workspace follows the default again, and the other keys stay
  cmd_subagents unset routine --ws alpha --json | jq -e '.ok == true' >/dev/null || { _subagent_clean; return 1; }
  ! grep -q 'alpha.routine' "$CEL_CONFIG_FILE" || { echo "the override is still in the file"; _subagent_clean; return 1; }
  grep -q 'scout: claude-haiku-5-5' "$CEL_CONFIG_FILE" && grep -q 'plan: claude-fable-5' "$CEL_CONFIG_FILE" || { echo "another key was lost"; _subagent_clean; return 1; }
  # the default goes
  cmd_subagents unset scout >/dev/null || { _subagent_clean; return 1; }
  assert_eq "$(cmd_subagents list --json | jq -c '[.default.scout, .default.plan, .workspaces[0].models.scout]')" '[null,"claude-fable-5",null]' || { _subagent_clean; return 1; }
  # nothing to remove, and an unknown class, are refused in words with nothing changed
  out="$(cmd_subagents unset scout 2>&1)" && { echo "removed what was not there"; _subagent_clean; return 1; }
  assert_contains "$out" "has no box default to remove" || { _subagent_clean; return 1; }
  out="$(cmd_subagents unset nonsense 2>&1)" && { _subagent_clean; return 1; }
  assert_contains "$out" "no task class named nonsense" || { _subagent_clean; return 1; }
  CEL_ROLE=solo cmd_subagents unset plan --check >/dev/null || { echo "--check refused"; _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
  _subagent_clean
}

test_cel_subagents_list_reads_the_config_section_once_whatever_the_workspace_count() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_config
  printf 'workspaces:\n  alpha: {path: "%s"}\n  beta: {path: "%s"}\n  gamma: {path: "%s"}\n' "$T" "$T" "$T" >"$GWT/registry.yaml"
  export CEL_REGISTRY="$GWT/registry.yaml"
  _subagent_yq_shim
  local out; out="$(cmd_subagents list --json)" || { _subagent_yq_off; _subagent_clean; return 1; }
  _subagent_yq_off
  assert_eq "$(jq -c '[.workspaces[].name, .default.scout, .workspaces[0].models.routine]' <<<"$out")" '["alpha","beta","gamma","claude-haiku-5-5","claude-sonnet-5-5"]' || { _subagent_clean; return 1; }
  assert_eq "$(_subagent_section_reads)" 1 || { echo "the subagents section was read $(_subagent_section_reads) times for three workspaces, want 1"; _subagent_clean; return 1; }
  _subagent_clean
}

test_cel_subagents_names_a_set_pool_as_not_applied_until_pools_apply() {
  _pools_ws; _pools_config; _subagent_box; _classes_registry
  assert_eq "$(cmd_subagents list --json | jq -c '.workspaces[0] | [.pool, .pool_set]')" '[null,"work"]' || { _subagent_clean; return 1; }
  assert_contains "$(cmd_subagents list)" "pool work (set, not applied)" || { _subagent_clean; return 1; }
  _pools_apply
  assert_eq "$(cmd_subagents list --json | jq -c '.workspaces[0] | [.pool, .pool_set]')" '["work","work"]' || { _subagent_clean; return 1; }
  local out; out="$(cmd_subagents list)"
  assert_contains "$out" "pool work" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  ! grep -q 'not applied' <<<"$out" || { echo "applied pools still say not applied"; _subagent_clean; return 1; }
  _subagent_clean
}

test_cel_subagents_checks_a_workspace_name_as_written_not_as_a_pattern() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box
  printf 'workspaces:\n  planeXscout: {path: "%s"}\n' "$T" >"$GWT/registry.yaml"
  export CEL_REGISTRY="$GWT/registry.yaml"
  local out rc=0
  out="$(cmd_subagents set scout claude-haiku-5-5 --ws plane.scout --check 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "no workspace named plane.scout" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  _subagent_clean
}

test_cel_subagents_unset_takes_out_a_quoted_override_and_leaves_a_near_miss() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  printf 'subagents:\n  "alpha.routine": claude-sonnet-5-5\n  alphaXroutine: claude-opus-5-5\n' >>"$CEL_CONFIG_FILE"
  cmd_subagents unset routine --ws alpha --json | jq -e '.ok == true' >/dev/null || { unset CEL_DECIDE_TTY; _subagent_clean; return 1; }
  ! grep -q 'alpha\.routine' "$CEL_CONFIG_FILE" || { echo "the quoted override is still in the file"; unset CEL_DECIDE_TTY; _subagent_clean; return 1; }
  grep -qF 'alphaXroutine: claude-opus-5-5' "$CEL_CONFIG_FILE" || { echo "a near-miss key was lost"; unset CEL_DECIDE_TTY; _subagent_clean; return 1; }
  assert_eq "$(cmd_subagents list --json | jq -c '.workspaces[0].overrides')" '{}' || { unset CEL_DECIDE_TTY; _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
  _subagent_clean
}
