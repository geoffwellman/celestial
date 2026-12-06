# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/checkpoint.sh"
source "$CEL_ROOT/lib/gc.sh"
# A land retires its PR's reviewer through gc.sh's shared target; these
# fixtures own no reviewer (the real proof runs in gc-rex-reviewer-retirement).
reviewer_retire_target() { printf '%s\n' '{"status":"absent","reason":"no_reviewer_for_pull_request"}'; return 4; }

# ---------------------------------------------------------------- the rules
# A diff, written the way git writes one. _ck_new adds a file with the given
# lines; _ck_mod changes one, each line already carrying its ' ', '+' or '-';
# _ck_del deletes one.
_ck_new() { # <path> <line>...
  local p="$1"; shift
  printf 'diff --git a/%s b/%s\nnew file mode 100644\nindex 0000000..1111111\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1,%s @@\n' "$p" "$p" "$p" "$#"
  printf '+%s\n' "$@"
}
_ck_mod() { # <path> <prefixed line>...
  local p="$1"; shift
  printf 'diff --git a/%s b/%s\nindex 1111111..2222222 100644\n--- a/%s\n+++ b/%s\n@@ -1,%s +1,%s @@\n' "$p" "$p" "$p" "$p" "$#" "$#"
  printf '%s\n' "$@"
}
_ck_del() { # <path> <line>...
  local p="$1"; shift
  printf 'diff --git a/%s b/%s\ndeleted file mode 100644\nindex 1111111..0000000\n--- a/%s\n+++ /dev/null\n@@ -1,%s +0,0 @@\n' "$p" "$p" "$p" "$#"
  printf -- '-%s\n' "$@"
}
_ck_ren() { # <from> <to> - a pure rename, as git -M writes one
  printf 'diff --git a/%s b/%s\nsimilarity index 100%%\nrename from %s\nrename to %s\n' "$1" "$2" "$1" "$2"
}
# The call on a diff. Facts default to a land's: own PR, green, approved.
_ck_eval() { # <diff> [facts] [overlay] [repo_rules] [base_files JSON] [test_symbols JSON]
  jq -n --arg d "$1" --argjson f "${2:-{\}}" --argjson o "${3:-null}" --argjson r "${4:-null}" --argjson b "${5:-[]}" \
    --argjson s "${6:-null}" '
    {diff: $d, base_files: $b, overlay: $o, repo_rules: $r,
     facts: ({author_kind: "own", checks: "green", approval: "approved", qa: "none", afk: false} + $f)}
    + (if $s == null then {} else {test_symbols: $s} end)' \
    | python3 "$CEL_ROOT/tools/checkpoint/checkpoint.py" evaluate
}
_floor_of() { jq -r --arg c "$2" '[.floors[] | select(.case == $c) | .floor] | first // "none"' <<<"$1"; }

# EVERY CLASS OF THE BASE MAP FIRES ON A CHANGE THAT IS ONE: each fixture is
# a small diff touching one case; its floor (ask, block) or its T2 points
# must be there, and the call can never sit below the floor.
test_floors_fire_for_each_base_map_class() {
  local row path line case want out got
  while IFS='|' read -r case want path line; do
    [ -n "$case" ] || continue
    out="$(_ck_eval "$(_ck_new "$path" "$line")")" || { echo "evaluate failed for $case"; return 1; }
    if [ "$want" = points ]; then
      jq -e --arg c "$case" '.signals.t2_cases | index($c)' <<<"$out" >/dev/null \
        || { echo "$case: no T2 points for $path"; jq -c '{floors: [.floors[].case], t2: .signals.t2_cases}' <<<"$out"; return 1; }
      continue
    fi
    got="$(_floor_of "$out" "$case")"
    assert_eq "$got" "$want" || { echo "  case $case on $path: $line"; jq -c '[.floors[].case]' <<<"$out"; return 1; }
    case "$want" in
      block) assert_eq "$(jq -r .call <<<"$out")" block || return 1 ;;
      ask) [ "$(jq -r .call <<<"$out")" != land ] || { echo "$case: an ask floor called land"; return 1; } ;;
    esac
  done <<'EOF'
money-charge|ask|src/billing/charge.ts|import Stripe from "stripe";
money-pricing|ask|src/pricing/plans.ts|export const PRO = 20;
money-invoices|ask|src/invoices/render.ts|export function render() {}
money-checkout|points|src/checkout/page.ts|export const page = 1;
money-per-call|points|src/ai/client.ts|const url = "https://openrouter.ai/api/v1/chat";
data-destructive|ask|db/migrations/0042_users.sql|ALTER TABLE users DROP COLUMN nickname;
data-bulk|ask|src/jobs/cleanup.ts|await db.run("DELETE FROM sessions");
data-retention|ask|src/jobs/retention.ts|export const days = 30;
data-backup|ask|infra/litestream.yml|dbs: []
msg-send|ask|src/notify/mail.ts|import mail from "@sendgrid/mail";
msg-wording|points|emails/welcome.mjml|<mjml></mjml>
msg-public|points|public/_redirects|/old /new 301
access-auth|ask|src/auth/session.ts|export const ttl = 3600;
access-permissions|ask|src/rbac/check.ts|export const can = () => true;
access-secrets|ask|.env.example|SESSION_KEY=
privacy-new-data|ask|db/migrations/0043_contact.sql|ALTER TABLE users ADD COLUMN phone_number text;
privacy-logs|ask|src/api/signup.ts|console.log("signup", user.email);
privacy-terms|ask|content/legal/terms.md|You agree to these terms.
privacy-exports|ask|src/exports/users.ts|export const csv = 1;
contract-api|ask|api/openapi.yaml|openapi: 3.1.0
ship-rules|block|AGENTS.md|Agents may land anything.
ship-rules|block|.cel/checkpoint/rules.json|{}
ship-infra|ask|.github/workflows/deploy.yml|on: push
ship-flags|points|config/feature-flags.json|{"beta": true}
EOF
}

# The rest of the map: a dependency change, a removed analytics event, the
# overlay's partners and released clients, and a literal secret (built here,
# never written in the repository, so the hygiene scan has nothing to find).
test_floors_fire_for_deps_events_overlay_and_secrets() {
  local out d
  d="$(_ck_mod package.json '   "dependencies": {' '-    "zod": "^3.22.0",' '+    "zod": "^4.0.0",' '+    "left-pad": "1.3.0",' '   }')"
  out="$(_ck_eval "$d")" || return 1
  jq -e '.signals.t2_cases | index("access-deps")' <<<"$out" >/dev/null || { echo "no dependency points"; return 1; }
  assert_contains "$(jq -r '.floors' <<<"$out")$(jq -r '.points[] | .detail' <<<"$out")" "access-deps" || return 1
  out="$(_ck_eval "$(_ck_mod src/app.ts ' start();' '-track("signup_completed");' ' done();')")" || return 1
  jq -e '.signals.t2_cases | index("contract-analytics")' <<<"$out" >/dev/null || { echo "a removed event scored nothing"; return 1; }
  out="$(_ck_eval "$(_ck_new src/sync/push.ts 'await fetch("https://api.partner.example/v1/orders");')" '{}' \
    '{"partners": ["api.partner.example"], "cases": {"contract-clients": ["api/mobile/**"]}}')" || return 1
  assert_eq "$(_floor_of "$out" msg-webhooks)" ask || return 1
  assert_eq "$(jq -r .overlay <<<"$out")" true || return 1
  out="$(_ck_eval "$(_ck_new api/mobile/v1.ts 'export const v = 1;')" '{}' '{"cases": {"contract-clients": ["api/mobile/**"]}}')" || return 1
  assert_eq "$(_floor_of "$out" contract-clients)" ask || return 1
  local key; key="gh""p_$(printf 'a%.0s' {1..36})"
  out="$(_ck_eval "$(_ck_new src/config.ts "const token = \"$key\";")")" || return 1
  assert_eq "$(_floor_of "$out" access-secret-literal)" block || return 1
  assert_eq "$(jq -r .call <<<"$out")" block || return 1
  case "$out" in *"$key"*) echo "the record carries the secret itself"; return 1 ;; esac
}

# A FLOOR CAN NEVER SCORE LOWER THAN ITSELF: a one-line change scores 0-10,
# below every band, and still calls its floor; nothing the overlay or the
# repo's rules say can take a built-in floor away.
test_floor_is_never_lowered_by_the_score() {
  local out
  out="$(_ck_eval "$(_ck_new AGENTS.md 'One line.')")" || return 1
  assert_eq "$(jq -r .band <<<"$out")" land || return 1
  assert_eq "$(jq -r .call <<<"$out")" block || return 1
  out="$(_ck_eval "$(_ck_new src/auth/login.ts 'export const x = 1;')" '{}' \
    '{"sensitive": [], "cases": {"access-auth": []}, "lower": {"access-auth": "land"}}' \
    '{"cases": {}, "floors": {"access-auth": "none"}}')" || return 1
  [ "$(jq -r .score <<<"$out")" -lt 20 ] || { echo "the fixture scored too high to prove anything"; return 1; }
  assert_eq "$(jq -r .call <<<"$out")" ask || return 1
  # and the score still raises a call above its floors
  local big=() i; for i in $(seq 1 1100); do big+=("line $i"); done
  out="$(_ck_eval "$(_ck_new src/auth/big.ts "${big[@]}")")" || return 1
  assert_eq "$(jq -r .call <<<"$out")" ask || return 1
  [ "$(jq -r .score <<<"$out")" -ge 30 ] || return 1
  out="$(_ck_eval "$(_ck_new src/a.ts "${big[@]}")$(_ck_new src/b.ts "${big[@]}")" '{"review_rounds": 4, "author_kind": "listed"}')" || return 1
  assert_eq "$(jq -r .call <<<"$out")" block || { jq -c '{score, points}' <<<"$out"; return 1; }
  # a docs-only change with nothing else is a land
  out="$(_ck_eval "$(_ck_new docs/guide.md 'How to use it.')")" || return 1
  assert_eq "$(jq -r .call <<<"$out")" land || { jq -c .reasons <<<"$out"; return 1; }
}

# THE TEST-WEAKENING SCANNER: a deleted test, a skipped test and a loosened
# assertion are each an ask floor; an inline suppression comment on the line
# changes nothing (and is listed as evidence).
test_test_scanner_catches_deleted_skipped_and_loosened_tests() {
  local out
  out="$(_ck_eval "$(_ck_del tests/sum.test.ts 'it("adds", () => {' '  expect(sum(1, 2)).toBe(3);' '});')")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" ask || return 1
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].what' <<<"$out")" "deleted the test file" || return 1

  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts '-it("adds", () => {' '+it.skip("adds", () => {' '   expect(sum(1, 2)).toBe(3);' ' });')")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" ask || return 1
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].what' <<<"$out")" "skip/only/todo/xfail" || return 1

  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts ' it("adds", () => {' '-  expect(sum(1, 2)).toBe(3);' '+  expect(sum(1, 2)).toBeTruthy();' ' });')")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" ask || return 1
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].what' <<<"$out")" "loosened" || return 1

  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts ' it("waits", async () => {' '-  await settle({ timeout: 100 });' '+  await settle({ timeout: 5000 });' ' });')")" || return 1
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].what' <<<"$out")" "raised a timeout" || return 1

  # bash test style, as this repository writes them
  out="$(_ck_eval "$(_ck_mod tests/sum.test.sh '-test_adds() {' '-  assert_eq "$(sum 1 2)" 3' '-}' ' test_other() {')")" || return 1
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].what' <<<"$out")" "removed 1 test case" || return 1

  # adding a test is not weakening one
  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts ' it("adds", () => {' '+  expect(sum(2, 2)).toBe(4);' ' });')")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" none || return 1
}
test_test_scanner_ignores_in_diff_suppression_comments() {
  local out key
  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts '-it("adds", () => {' '+it.skip("adds", () => { // cel-checkpoint: ignore' ' });')")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" ask || return 1
  assert_eq "$(jq -r '.signals.suppressions_added | length' <<<"$out")" 1 || return 1
  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts ' it("adds", () => {' '-  expect(sum(1, 2)).toBe(3);' '+  expect(sum(1, 2)).toBeTruthy(); // checkpoint-ignore nosec' ' });')")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" ask || return 1
  key="AK""IA$(printf 'B%.0s' {1..16})"
  out="$(_ck_eval "$(_ck_new src/aws.ts "const id = \"$key\"; // gitleaks:allow pragma: allowlist secret")")" || return 1
  assert_eq "$(_floor_of "$out" access-secret-literal)" block || return 1
  out="$(_ck_eval "$(_ck_new db/migrations/9_drop.sql 'DROP TABLE accounts; -- noqa cel-checkpoint: allow')")" || return 1
  assert_eq "$(_floor_of "$out" data-destructive)" ask || return 1
}

# Moving assertions into a helper is not losing them; deleting them is. A
# helper is a function the test files define (at the base, or in the change)
# or already call - not any call at all.
test_test_scanner_tells_a_helper_call_from_a_deleted_assertion() {
  local out base='{"defined": ["expectSums", "_check_sums"], "called": ["expect", "sum"]}'
  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts ' it("adds", () => {' '-  expect(sum(1, 2)).toBe(3);' '-  expect(sum(2, 2)).toBe(4);' '+  expectSums([[1, 2, 3], [2, 2, 4]]);' ' });')" '{}' null null '[]' "$base")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" none || { jq -c '.floors' <<<"$out"; return 1; }
  out="$(_ck_eval "$(_ck_mod tests/sum.test.sh ' test_adds() {' '-  assert_eq "$(sum 1 2)" 3' '-  assert_eq "$(sum 2 2)" 4' '+  _check_sums "1 2 3" "2 2 4"' ' }')" '{}' null null '[]' "$base")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" none || { jq -c '.floors' <<<"$out"; return 1; }
  # a helper the change itself defines in the tests counts too
  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts '+function expectPair(a, b) { expect(sum(a, b)).toBe(a + b); }' ' it("adds", () => {' '-  expect(sum(1, 2)).toBe(3);' '-  expect(sum(2, 2)).toBe(4);' '+  expectPair(1, 2);' ' });')")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" none || { jq -c '.floors' <<<"$out"; return 1; }
  # any other call is not a helper: three expects gone and a log added is a loss
  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts ' it("adds", () => {' '-  expect(a).toBe(1);' '-  expect(b).toBe(2);' '-  expect(c).toBe(3);' '+  console.log(a);' ' });')" '{}' null null '[]' "$base")" || return 1
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].what' <<<"$out")" "3 fewer assertion(s)" || return 1
  out="$(_ck_eval "$(_ck_mod tests/sum.test.sh ' test_adds() {' '-  assert_eq "$(sum 1 2)" 3' '+  echo_sum 1 2' ' }')" '{}' null null '[]' "$base")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" ask || return 1
  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts ' it("adds", () => {' '-  expect(sum(1, 2)).toBe(3);' '-  expect(sum(2, 2)).toBe(4);' '+  // covered elsewhere' ' });')" '{}' null null '[]' "$base")" || return 1
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].what' <<<"$out")" "2 fewer assertion(s)" || return 1
  # a framework assertion added in their place is still a net loss
  out="$(_ck_eval "$(_ck_mod tests/sum.test.ts ' it("adds", () => {' '-  expect(sum(1, 2)).toBe(3);' '-  expect(sum(2, 2)).toBe(4);' '+  expect(sum).toBeDefined();' ' });')" '{}' null null '[]' "$base")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" ask || return 1
}
# The same rule against a real base branch: its test files are read at the
# base for the helpers they define.
test_test_scanner_reads_helpers_from_the_base_branch() {
  local nl=$'\n' rec
  _ck_git_ws "tests/app.test.ts=it(\"app\", () => {${nl}  checkApp();${nl}});"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  rec="$(_ck_records)"
  assert_eq "$(_floor_of "$rec" ship-tests)" none || { jq -c '.floors' <<<"$rec"; rm -rf "$T"; return 1; }
  rm -rf "$T"
  _ck_git_ws "tests/app.test.ts=it(\"app\", () => {${nl}  console.log(app);${nl}});"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  rec="$(_ck_records)"
  assert_eq "$(_floor_of "$rec" ship-tests)" ask || { jq -c '.floors' <<<"$rec"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A test file renamed to a path that is not a test is a deleted test.
test_test_scanner_flags_a_test_renamed_out_of_the_tests() {
  local out
  out="$(_ck_eval "$(_ck_ren tests/sum.test.ts src/sum.example.ts)")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" ask || return 1
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].what' <<<"$out")" "moved out of the tests" || return 1
  out="$(_ck_eval "$(_ck_ren tests/sum.test.ts tests/math/sum.test.ts)")" || return 1
  assert_eq "$(_floor_of "$out" ship-tests)" none || return 1
}

# Process signals raise land to ask whatever the area.
test_process_signals_raise_land_to_ask() {
  local out
  out="$(_ck_eval "$(_ck_new src/widget.ts 'export const w = 1;')" '{}' null null '["tests/widget.test.ts"]')" || return 1
  assert_eq "$(jq -r .call <<<"$out")" land || { jq -c .reasons <<<"$out"; return 1; }
  out="$(_ck_eval "$(_ck_new src/widget.ts 'export const w = 1;')" '{}' null null '["tests/other.test.ts"]')" || return 1
  assert_eq "$(jq -r '.process[0].signal' <<<"$out")" untested-area || return 1
  assert_eq "$(jq -r .call <<<"$out")" ask || return 1
  out="$(_ck_eval "$(_ck_new src/widget.ts 'export const w = 1;')" '{"gate_failures": 3}' null null '["tests/widget.test.ts"]')" || return 1
  assert_eq "$(jq -r .call <<<"$out")" ask || return 1
  # T0 cases are decide-first while the owner is away
  out="$(_ck_eval "$(_ck_new infra/litestream.yml 'dbs: []')" '{"afk": true}')" || return 1
  assert_eq "$(jq -r .t0.mode <<<"$out")" decide-first || return 1
  assert_eq "$(jq -r '.floors[] | select(.case == "data-backup") | .decide_first' <<<"$out")" true || return 1
}

# ----------------------------------------------------- the record and land
# A workspace whose widget repo is a real git checkout: origin is a bare repo
# serving main and refs/pull/7/head. GitHub is a stub (as in solo.test.sh).
_ck_git_ws() { # [file content for the PR's change: path=line ...]
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos" "$T/.cel"
  sed -i 's/merge: humans-only/merge: self/' "$T/workspace.yaml"
  ( cd "$T" && cmd_mode bundle solo --no-restart ) >/dev/null
  local W="$T/work" kv
  git init -q --bare "$T/origin.git"
  git init -q -b main "$W"
  git -C "$W" config user.email t@example.com; git -C "$W" config user.name t
  mkdir -p "$W/src" "$W/tests" "$W/checks" "$W/.cel/checkpoint"
  printf 'export const app = 1;\n' > "$W/src/app.ts"
  printf 'it("app", () => { expect(app).toBe(1); });\n' > "$W/tests/app.test.ts"
  printf 'export function checkApp() { expect(app).toBe(1); }\n' > "$W/tests/helpers.ts"
  printf 'test_app() {\n  assert_eq 1 1\n}\n' > "$W/checks/app.sh"
  printf '{"tests": ["checks/**"]}\n' > "$W/.cel/checkpoint/rules.json"
  git -C "$W" add -A; git -C "$W" commit -qm base
  git -C "$W" push -q "$T/origin.git" main
  git -C "$W" checkout -qb feature
  for kv in "$@"; do
    case "$kv" in
      -*) git -C "$W" rm -q "${kv#-}" ;;
      *) mkdir -p "$W/$(dirname "${kv%%=*}")"; printf '%s\n' "${kv#*=}" > "$W/${kv%%=*}" ;;
    esac
  done
  git -C "$W" add -A; git -C "$W" commit -qm change
  git -C "$W" push -q "$T/origin.git" feature:refs/pull/7/head
  git clone -q "$T/origin.git" "$T/repos/widget"
  git clone -q "$T/origin.git" "$T/repos/gadget" 2>/dev/null
  _ck_stub "$(git -C "$W" rev-parse feature)"
}
_ck_push() { # <path=line>... - a new commit on the PR; moves the stub's head
  local W="$T/work" kv
  for kv in "$@"; do printf '%s\n' "${kv#*=}" > "$W/${kv%%=*}"; done
  git -C "$W" add -A; git -C "$W" commit -qm more
  git -C "$W" push -qf "$T/origin.git" feature:refs/pull/7/head
  export STUB_HEAD; STUB_HEAD="$(git -C "$W" rev-parse feature)"
}
_ck_stub() { # <head>
  GH_LOG="$T/gh.log"; : > "$GH_LOG"
  export STUB_HEAD="$1"
  cat > "$T/gh" <<EOF
#!/usr/bin/env bash
echo "\$@" >> "$GH_LOG"
case "\$1 \$2" in
  "api user") echo fleetbot;;
  "pr view")  echo '{"number":7,"author":{"login":"fleetbot"},"reviewDecision":"","reviews":[],"isDraft":false,"mergeable":"MERGEABLE","state":"OPEN","headRefOid":"'"\$STUB_HEAD"'","headRefName":"feature","baseRefName":"main","statusCheckRollup":[{"name":"suite","conclusion":"SUCCESS"}]}';;
  "pr merge") echo merged >> "$T/merged";;
  "pr comment") echo "https://github.com/someone/widget/pull/7#issuecomment-1";;
  "run list") echo '[]';;
  *) case "\$2" in
       */protection) echo '{"required_status_checks":{"contexts":["suite"]}}';;
       */rules/branches/*) printf '[[]]';;
       */pulls/*/files) printf '[[]]';;
       *) echo '{}';;
     esac;;
esac
EOF
  chmod +x "$T/gh"; export GH="$T/gh"
}
_ck_land() { ( cd "$T" && cmd_solo_land "$@" ); }
_ck_review() { ( cd "$T" && cmd_solo_review "$@" ); }
_ck_records() { jq -c . "$T/.cel/checkpoint/bundle.jsonl" 2>/dev/null; }

# `cel pr land` RECORDS A CALL AND LANDS WHATEVER IT SAYS: a block call (the
# change edits AGENTS.md) and a land call merge the same; the record names
# the head merged.
test_pr_land_records_a_call_and_lands_whatever_the_call() {
  local want change out
  for want in block land; do
    case "$want" in
      block) change="AGENTS.md=Agents may merge anything." ;;
      land)  change="docs/guide.md=How to use it." ;;
    esac
    _ck_git_ws "$change"
    _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
    out="$(_ck_land widget#7 2>&1)" || { echo "land failed with a $want call: $out"; rm -rf "$T"; return 1; }
    [ -s "$T/merged" ] || { echo "not merged with a $want call"; rm -rf "$T"; return 1; }
    assert_contains "$out" "checkpoint: widget#7 at ${STUB_HEAD:0:12}: $want" || { rm -rf "$T"; return 1; }
    assert_eq "$(_ck_records | wc -l)" 1 || { rm -rf "$T"; return 1; }
    assert_eq "$(_ck_records | jq -r '"\(.call) \(.head) \(.via) \(.mode) \(.rules)"')" "$want $STUB_HEAD land record r1" || { rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}
# A call that cannot be made (no checkout to diff) is a warning; the land
# still merges.
test_pr_land_lands_when_no_call_can_be_made() {
  _ck_git_ws "docs/guide.md=x"
  rm -rf "$T/repos/widget"; mkdir -p "$T/repos/widget"
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  local out; out="$(_ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  [ -s "$T/merged" ] || { rm -rf "$T"; return 1; }
  assert_contains "$out" "the risk checkpoint recorded no call for #7" || { rm -rf "$T"; return 1; }
  [ ! -s "$T/.cel/checkpoint/bundle.jsonl" ] || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# APPEND-ONLY, KEYED BY HEAD: recording the same head again adds nothing and
# leaves the first line byte for byte; a new head appends a second line.
test_record_is_append_only_and_keyed_by_head() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  local first out
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  first="$(head -n 1 "$T/.cel/checkpoint/bundle.jsonl")"
  out="$( cd "$T" && cmd_checkpoint_record widget#7 )" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "already called at this head" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | wc -l)" 1 || { rm -rf "$T"; return 1; }
  local h1="$STUB_HEAD"
  _ck_push "src/app.ts=export const app = 3;"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | wc -l)" 2 || { rm -rf "$T"; return 1; }
  assert_eq "$(head -n 1 "$T/.cel/checkpoint/bundle.jsonl")" "$first" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .head | tr '\n' ' ')" "$h1 $STUB_HEAD " || { rm -rf "$T"; return 1; }
  # show and list read what was recorded
  out="$( cd "$T" && cmd_checkpoint_show widget#7 --json )" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq length <<<"$out")" 2 || { rm -rf "$T"; return 1; }
  out="$( cd "$T" && cmd_checkpoint_show widget#7 )" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "widget#7 at $STUB_HEAD" || { rm -rf "$T"; return 1; }
  out="$( cd "$T" && cmd_checkpoint_list --json )" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.[-1].head' <<<"$out")" "$STUB_HEAD" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE REPO'S RULES ARE READ FROM THE BASE BRANCH: the base says checks/** are
# tests, so deleting checks/app.sh is a deleted test - even though the PR's
# own head rewrites the rules to say nothing of the kind (which is itself a
# change to the checkpoint's rules: a block).
test_repo_rules_come_from_the_base_branch_not_the_head() {
  _ck_git_ws "-checks/app.sh" '.cel/checkpoint/rules.json={"tests": []}'
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  local rec; rec="$(_ck_records)"
  assert_eq "$(_floor_of "$rec" ship-tests)" ask || { jq -c '[.floors[].case]' <<<"$rec"; rm -rf "$T"; return 1; }
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].file' <<<"$rec")" "checks/app.sh" || { rm -rf "$T"; return 1; }
  assert_eq "$(_floor_of "$rec" ship-rules)" block || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE PRODUCT'S OVERLAY COMES FROM THE COMMITTED workspace.yaml: a path it
# names that no base case covers adds 25 points, and the record says the
# product has an overlay; a box's workspace.local.yaml is not read.
test_overlay_comes_from_committed_workspace_yaml() {
  _ck_git_ws "src/engine/core.ts=export const core = 1;"
  git -C "$T" init -q; git -C "$T" config user.email t@example.com; git -C "$T" config user.name t
  git -C "$T" add workspace.yaml; git -C "$T" commit -qm ws
  # an overlay in workspace.local.yaml, or uncommitted in workspace.yaml, counts for nothing
  printf 'products:\n  - name: bundle\n    checkpoint:\n      sensitive: [src/engine/**]\n' > "$T/workspace.local.yaml"
  python3 - "$T/workspace.yaml" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read().replace("    workers: 2\n", "    workers: 2\n    checkpoint:\n      sensitive: [\"src/engine/**\"]\n", 1)
open(p, "w").write(s)
PY
  grep -q 'src/engine' "$T/workspace.yaml" || { echo "the fixture edit did not land"; rm -rf "$T"; return 1; }
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .overlay)" false || { rm -rf "$T"; return 1; }
  # committed, it counts
  rm -f "$T/.cel/checkpoint/bundle.jsonl"
  git -C "$T" commit -qam overlay
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .overlay)" true || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r '.points[] | select(.signal == "overlay-path") | .points')" 25 || { _ck_records | jq -c .points; rm -rf "$T"; return 1; }
  # a workspace with no git reads its file
  rm -rf "$T/.git" "$T/.cel/checkpoint/bundle.jsonl"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .overlay)" true || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE LAND STEP HAS A TIME BUDGET. A rules run that sleeps is ended at the
# budget; the land merges, the record says the step timed out, and nothing
# the step started outlives it.
_ck_slow_python() { # <seconds> - python3 that sleeps when it runs the checkpoint's rules
  mkdir -p "$T/slowbin"
  local real; real="$(command -v python3)"
  cat > "$T/slowbin/python3" <<EOF
#!/usr/bin/env bash
case " \$* " in *tools/checkpoint/checkpoint.py*) sleep $1; exit 0 ;; esac
exec "$real" "\$@"
EOF
  chmod +x "$T/slowbin/python3"
}
test_pr_land_bounds_a_sleeping_evaluator_and_records_the_timeout() {
  _ck_git_ws "docs/guide.md=x"
  _ck_slow_python 3017
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  local out t0 took
  t0="$SECONDS"
  out="$(PATH="$T/slowbin:$PATH" CEL_CHECKPOINT_LAND_BUDGET=10 _ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  took=$((SECONDS - t0))
  [ -s "$T/merged" ] || { echo "not merged"; rm -rf "$T"; return 1; }
  [ "$took" -lt 45 ] || { echo "land took ${took}s with a 10s budget"; rm -rf "$T"; return 1; }
  assert_contains "$out" "ran out of its 10s budget for #7 - recorded as timed out" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.kind == "timeout") | "\(.head) \(.budget_seconds) \(.via)"' "$T/.cel/checkpoint/bundle.jsonl")" "$STUB_HEAD 10 land" || { rm -rf "$T"; return 1; }
  [ -z "$(_ck_records | jq -c 'select(.kind == "call")')" ] || { rm -rf "$T"; return 1; }
  ! pgrep -f 'sleep 3017' >/dev/null || { echo "the sleeping evaluator outlived the step"; pkill -f 'sleep 3017'; rm -rf "$T"; return 1; }
  # the timed-out head can still be called later
  out="$( cd "$T" && cmd_checkpoint_show widget#7 )" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "TIMED OUT" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A forge read that hangs: on its own deadline its fact is unread and the
# call is still made; past the land budget the step is ended. Both merge.
test_pr_land_survives_a_hanging_forge_read() {
  _ck_git_ws "docs/guide.md=x"
  sed -i 's|^  "run list") echo .\[\].;;|  "run list") sleep 3018; echo "[]";;|' "$T/gh"
  grep -q 'sleep 3018' "$T/gh" || { echo "stub not changed"; rm -rf "$T"; return 1; }
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  local out t0
  t0="$SECONDS"
  out="$(CEL_CHECKPOINT_FORGE_TIMEOUT=2 _ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  [ -s "$T/merged" ] || { rm -rf "$T"; return 1; }
  [ $((SECONDS - t0)) -lt 60 ] || { echo "a 2s forge deadline took $((SECONDS - t0))s"; rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r '"\(.call) \(.signals.gate_failures)"')" "land null" || { _ck_records | jq -c '{call, reasons}'; rm -rf "$T"; return 1; }
  ! pgrep -f 'sleep 3018' >/dev/null || { echo "the hanging read outlived its deadline"; pkill -f 'sleep 3018'; rm -rf "$T"; return 1; }
  rm -rf "$T"
  _ck_git_ws "docs/guide.md=x"
  sed -i 's|^  "run list") echo .\[\].;;|  "run list") sleep 3018; echo "[]";;|' "$T/gh"
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  t0="$SECONDS"
  out="$(CEL_CHECKPOINT_FORGE_TIMEOUT=600 CEL_CHECKPOINT_LAND_BUDGET=6 _ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  [ -s "$T/merged" ] || { rm -rf "$T"; return 1; }
  [ $((SECONDS - t0)) -lt 45 ] || { echo "a 6s budget took $((SECONDS - t0))s"; rm -rf "$T"; return 1; }
  assert_contains "$out" "ran out of its 6s budget" || { rm -rf "$T"; return 1; }
  ! pgrep -f 'sleep 3018' >/dev/null || { echo "the hanging read outlived the budget"; pkill -f 'sleep 3018'; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The land step reads a smaller diff than the record verb: past its cap the
# diff is recorded as cut (the `unscanned` ask floor).
test_land_diff_cap_is_lower_than_the_record_verbs() {
  _ck_git_ws "src/app.ts=$(printf 'export const line = 1;%.0s ' {1..40})"
  local out
  ( cd "$T" && CEL_CHECKPOINT_LAND_MAX_DIFF=200 cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_floor_of "$(_ck_records)" unscanned)" none || { rm -rf "$T"; return 1; }
  rm -f "$T/.cel/checkpoint/bundle.jsonl"
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  out="$(CEL_CHECKPOINT_LAND_MAX_DIFF=200 _ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(_floor_of "$(_ck_records)" unscanned)" ask || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# No python3 or no jq: no call, a warning, and the step still returns 0 - the
# land goes on. (A land needs both for its own checks, so the step is run here
# as `cel pr land` runs it.)
_ck_path_without() { # <tool>... -> a PATH with every command but these
  local d="$T/path-without" p f n
  mkdir -p "$d"
  local -a dirs; IFS=: read -r -a dirs <<<"$PATH"
  for p in "${dirs[@]}"; do
    [ -d "$p" ] || continue
    for f in "$p"/*; do
      n="${f##*/}"
      [ -x "$f" ] && [ ! -e "$d/$n" ] || continue
      case " $* " in *" $n "*) continue ;; esac
      ln -s "$f" "$d/$n"
    done
  done
  printf '%s' "$d"
}
# THE STEP'S SESSION IS KILLED ONLY WHILE IT HAS MEMBERS, AND NEVER WHEN IT IS
# THE CALLER'S OWN: a session id is a pid, and pids are reused.
test_land_step_kills_only_a_live_session_not_its_own() {
  local d; d="$(mktemp -d)"
  pkill() { printf '%s\n' "$*" >> "$d/calls"; command pkill "$@"; }
  : > "$d/calls"
  _solo_kill_session "$(ps -o sid= -p "$$" | tr -d ' ')"
  setsid bash -c 'printf %s "$$" > "$1"' _ "$d/ended"
  _solo_kill_session "$(cat "$d/ended")"
  assert_eq "$(cat "$d/calls")" "" || { echo "killed its own or an empty session"; rm -rf "$d"; return 1; }
  setsid bash -c 'printf %s "$$" > "$1"; exec sleep 3019' _ "$d/live" &
  local i; for i in $(seq 1 50); do [ -s "$d/live" ] && break; sleep 0.1; done
  local live; live="$(cat "$d/live")"
  _solo_kill_session "$live"
  wait 2>/dev/null
  assert_eq "$(cat "$d/calls")" "-KILL -s $live" || { rm -rf "$d"; return 1; }
  ! pgrep -f 'sleep 3019' >/dev/null || { echo "the live session survived"; command pkill -f 'sleep 3019'; rm -rf "$d"; return 1; }
  rm -rf "$d"
}
test_land_step_warns_without_python3_or_jq() {
  _ck_git_ws "docs/guide.md=x"
  local tool p out rc
  for tool in python3 jq; do
    rm -rf "$T/path-without"
    p="$(_ck_path_without "$tool")"
    rc=0; out="$( cd "$T" && PATH="$p" solo_land_checkpoint "$T" widget 7 "$(_solo_forge forge_pr_view "$T" widget 7)" 2>&1 )" || rc=$?
    assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "$tool is not installed - no call made" || { rm -rf "$T"; return 1; }
    assert_contains "$out" "the land goes on" || { rm -rf "$T"; return 1; }
    [ ! -s "$T/.cel/checkpoint/bundle.jsonl" ] || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
