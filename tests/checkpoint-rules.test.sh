# shellcheck shell=bash
# tests/checkpoint.test.sh, split by topic (b246): the rules of the checkpoint: floors, the scanners, and the rule evaluator's own verdicts.
# The shared fixtures and rules are in tests/lib/checkpoint-helpers.sh.
source "$CEL_ROOT/tests/lib/checkpoint-helpers.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)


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

# ----------------------------------------------------------------- rules r5
# AN INVOICE OR PAYROLL IS A MONEY DOCUMENT WHEREVER THE WORD IS IN ITS PATH.
# Up to r4 money-invoices saw one only where a part of the path started with
# the word (src/invoices/, payroll-run.ts): customer_invoices.ts,
# staff-payroll/ and CustomerInvoices.tsx went unseen. From r5 a path that
# holds "invoic" or "payroll" anywhere, in any case, fires. It only raises:
# a receipt that is not money, a sandbox's receipt, a bundle beside its own
# source and a test fixture fire no more than under r4.
test_r5_money_invoices_fires_on_an_invoice_or_payroll_anywhere_in_a_path() {
  local path out
  while IFS= read -r path; do
    out="$(_ck_eval "$(_ck_new "$path" 'total = 1')")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(_floor_of "$out" money-invoices)" ask || { echo "  $path"; return 1; }
    [ "$(jq -r .call <<<"$out")" != land ] || { echo "$path: a money document called land"; return 1; }
  done <<'EOF'
src/customer_invoices.ts
staff-payroll/run.py
services/hr/monthly_payroll.go
src/components/CustomerInvoices.tsx
lib/PayrollRun.kt
src/billing/sendInvoice.ts
app/models/invoicer.rb
db/migrations/0042_create_invoices.sql
EOF
}
test_r5_money_invoices_still_not_on_a_non_money_receipt_a_bundle_or_a_test_fixture() {
  local path out
  while IFS= read -r path; do
    out="$(_ck_eval "$(_ck_new "$path" 'total = 1')")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(_floor_of "$out" money-invoices)" none || { echo "  $path"; return 1; }
  done <<'EOF'
rust/crates/widget-sandbox/src/receipt.rs
src/runs/receipt.ts
services/delivery/receipts/render.go
chat/receipts/read.ts
src/steps/unledgered.rs
tests/fixtures/customer_invoices.json
tests/payroll.test.sh
docs/invoicing.md
EOF
  # a rebuilt bundle beside its own app's source, whose lines name invoices
  out="$(_ck_eval "$(_ck_touch web/app/src/main.ts; _ck_new "$_CK_BUNDLE" "$(_ck_bundle_line)var i={invoices:[],payroll:0};")")" || return 1
  assert_eq "$(jq -c '[.machine_written.skipped, [.floors[].case | select(. == "money-invoices")]]' <<<"$out")" '[1,[]]' || return 1
}

# ----------------------------------------------------------------- rules r4
# A FINANCIAL REPORT OR A LEDGER IS A MONEY DOCUMENT. money-invoices is
# titled "invoices, receipts, financial reports", but before r4 no rule read
# a report, and a ledger only at the start of a path's part. From r4 it
# fires on a report or a statement at a path that names finance, on a
# financial statement by its own name, on a ledger wherever the word is in
# the path, on a table statement that creates or changes a ledger table,
# and on what the product's overlay names. It only raises: a sandbox's
# receipt still does not fire it, a bundle beside its own source is not read
# for the table statement, and a report or statement that names no finance
# is no money document.
test_r4_money_invoices_fires_on_financial_reports_statements_and_ledgers() {
  local path line out
  while IFS= read -r path; do
    out="$(_ck_eval "$(_ck_new "$path" 'total = 1')")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(_floor_of "$out" money-invoices)" ask || { echo "  $path"; return 1; }
    [ "$(jq -r .call <<<"$out")" != land ] || { echo "$path: a money document called land"; return 1; }
  done <<'EOF'
src/finance/reports/quarterly.ts
reports/finance/q3.ts
src/sales-report.ts
app/financial_report.py
web/templates/revenue-report.html
billing/statements/export.ts
src/tax-statements/render.go
src/bank-statement.ts
src/financials/q3.ts
lib/balance_sheet.rb
src/accounting/trial-balance.ts
src/gl/general_ledger.rs
db/migrations/0042_create_ledger_entries.sql
EOF
  # a ledger table, created or changed by a migration whose name says nothing
  while IFS='|' read -r path line; do
    out="$(_ck_eval "$(_ck_new "$path" "$line")")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(_floor_of "$out" money-invoices)" ask || { echo "  $path: $line"; return 1; }
    assert_contains "$(jq -r '.floors[] | select(.case == "money-invoices") | .evidence[0].what' <<<"$out")" "adds " || return 1
  done <<'EOF'
db/migrations/0007_init.sql|CREATE TABLE IF NOT EXISTS general_ledger (
prisma/migrations/20261201_init/migration.sql|CREATE TABLE "LedgerEntry" (
db/migrations/0008_memo.sql|ALTER TABLE ledger_entries ADD COLUMN memo text;
db/migrate/20261201_add_lines.rb|    create_table :ledger_lines do |t|
migrations/20261201_entries.js|  await knex.schema.createTable("journal_ledger", (t) => {
EOF
  # and a report path the product's overlay names, as for any case
  out="$(_ck_eval "$(_ck_new reports/weekly.ts 'total = 1')" '{}' '{"cases": {"money-invoices": ["reports/**"]}}')" || return 1
  assert_eq "$(_floor_of "$out" money-invoices)" ask || return 1
}
test_r4_money_invoices_still_not_on_a_sandbox_receipt_a_bundle_beside_its_source_or_another_report() {
  local path line out
  # a report or a statement that names no finance, a word that only holds
  # "ledger", a ledger named outside a table statement, a document
  while IFS='|' read -r path line; do
    out="$(_ck_eval "$(_ck_new "$path" "${line:-total = 1}")")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(_floor_of "$out" money-invoices)" none || { echo "  $path: $line"; return 1; }
  done <<'EOF'
rust/crates/widget-sandbox/src/receipt.rs|
src/reports/coverage.ts|
tools/widget/scripts/generate_report.py|
src/db/transactions/statement.rs|
src/parser/statements/export.ts|
src/memory-bank/report.ts|
src/steps/unledgered.rs|
src/app.ts|const ledger = new Ledger();
src/queries.ts|db.all("SELECT * FROM ledger_entries");
docs/finance-report.md|
EOF
  # the first live receipt case is still a land
  out="$(_ck_eval "$(_ck_mod rust/crates/widget-sandbox/src/receipt.rs ' pub struct Receipt {' '+    pub state: String,' ' }')" \
    '{}' null null '["tests/receipt.test.sh"]')" || return 1
  assert_eq "$(jq -r .call <<<"$out")" land || { jq -c .reasons <<<"$out"; return 1; }
  # a rebuilt bundle beside its own app's source is not read for a ledger
  # table; the same bundle with no source of its build is read in full, as
  # every case that reads lines reads it
  line="$(_ck_bundle_line)db.exec(\"CREATE TABLE general_ledger (id integer)\");"
  out="$(_ck_eval "$(_ck_touch web/app/src/main.ts; _ck_new "$_CK_BUNDLE" "$line")")" || return 1
  assert_eq "$(jq -c '[.machine_written.skipped, [.floors[].case | select(. == "money-invoices")]]' <<<"$out")" '[1,[]]' || return 1
  out="$(_ck_eval "$(_ck_new "$_CK_BUNDLE" "$line")")" || return 1
  assert_eq "$(_floor_of "$out" money-invoices)" ask || return 1
}

# ----------------------------------------------------------------- rules r3
# A REVIEW'S SCOPE DRIFT IS A PROCESS SIGNAL. The PR's reviewer says, at the
# head called, that the change drifted from its handover (scope, size,
# non_convergence): a land call is raised to ask and the reason names the
# word. `none`, or no word at this head, changes nothing; the score is not
# touched and a block stays a block. A recorded call keeps the word with its
# signals, so a replay reads it again: a call recorded before r3 has none,
# and is remade exactly as it was.
test_r3_a_reviews_scope_drift_raises_land_to_ask() {
  local diff out word base
  diff="$(_ck_new src/widget.ts 'export const w = 1;')"
  base="$(_ck_eval "$diff" '{}' null null '["tests/widget.test.ts"]')" || return 1
  assert_eq "$(jq -c '[.rules, .call, .process, .signals.scope_drift]' <<<"$base")" '["r6","land",[],null]' || return 1
  out="$(_ck_eval "$diff" '{"scope_drift": "none"}' null null '["tests/widget.test.ts"]')" || return 1
  assert_eq "$(jq -c '[.call, .process]' <<<"$out")" '["land",[]]' || return 1
  for word in scope size non_convergence; do
    out="$(_ck_eval "$diff" "{\"scope_drift\": \"$word\"}" null null '["tests/widget.test.ts"]')" || return 1
    assert_eq "$(jq -c '[.call, .score, .process[].signal]' <<<"$out")" "[\"ask\",$(jq .score <<<"$base"),\"scope-drift\"]" || { jq -c .reasons <<<"$out"; return 1; }
    assert_contains "$(jq -r '.reasons | join("\n")' <<<"$out")" "process: scope-drift (the review at this head says the change drifted from its handover: $word)" || return 1
  done
  # never lowers: changes asked at this head is still a block
  out="$(_ck_eval "$diff" '{"scope_drift": "size", "approval": "changes"}' null null '["tests/widget.test.ts"]')" || return 1
  assert_eq "$(jq -r .call <<<"$out")" block || return 1
  # a replay reads the word back from the record; an older call has none
  assert_eq "$(python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import checkpoint
drifted = json.loads(sys.argv[2])
older = dict(drifted, rules="r2", signals={k: v for k, v in drifted["signals"].items() if k != "scope_drift"})
for rec in (drifted, older):
    print(checkpoint.decide(checkpoint.seen_of(rec))["call"])' "$CEL_ROOT/tools/checkpoint" "$out" | paste -sd' ')" "block block" || return 1
  out="$(_ck_eval "$diff" '{"scope_drift": "scope"}' null null '["tests/widget.test.ts"]')" || return 1
  assert_eq "$(python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import checkpoint
drifted = json.loads(sys.argv[2])
older = dict(drifted, rules="r2", call="land", process=[], signals={k: v for k, v in drifted["signals"].items() if k != "scope_drift"})
for rec in (drifted, older):
    print(checkpoint.decide(checkpoint.seen_of(rec))["call"])' "$CEL_ROOT/tools/checkpoint" "$out" | paste -sd' ')" "ask land" || return 1
}

# ----------------------------------------------------------------- rules r2
# Three signals r1 read wrongly, each fixed where it is read. Every fix is
# shown both ways: it no longer fires where it was wrong, and it still fires
# where it was right.

# A MONEY DOCUMENT IS NOT A RECEIPT OF SOMETHING ELSE. money-invoices is for
# an invoice, a ledger, payroll and a receipt - but not a receipt whose path
# says what it is of, a sandbox, a run, a delivery or a read receipt, and
# names no money. A hard floor fires when unsure: a receipt at a path that
# says nothing fires, and so does one of those four at a path that also
# names money. r2 fires nowhere r1 did not, and a receipt is read where r1
# read it, at the start of a path component.
test_r2_money_invoices_is_not_fired_by_a_sandbox_run_delivery_or_read_receipt() {
  local path out
  while IFS= read -r path; do
    out="$(_ck_eval "$(_ck_new "$path" 'receipt = 1')")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(_floor_of "$out" money-invoices)" none || { echo "  $path"; return 1; }
  done <<'EOF'
rust/crates/widget-sandbox/src/receipt.rs
src/runs/receipt.ts
services/delivery/receipts/render.go
chat/receipts/read.ts
src/payment-receipt.ts
EOF
  # the first live case: a line added to a sandbox's receipt format, which a
  # test names, is a land
  out="$(_ck_eval "$(_ck_mod rust/crates/widget-sandbox/src/receipt.rs ' pub struct Receipt {' '+    pub state: String,' ' }')" \
    '{}' null null '["tests/receipt.test.sh"]')" || return 1
  assert_eq "$(jq -r .call <<<"$out")" land || { jq -c .reasons <<<"$out"; return 1; }
}
test_r2_money_invoices_still_fires_on_every_other_receipt_and_on_invoices_ledgers_and_payroll() {
  local path out
  # a receipt where the path names money; a receipt of one of the four kinds
  # where it names money too; a receipt at a path that says nothing; and an
  # invoice, a ledger and payroll as ever
  while IFS= read -r path; do
    out="$(_ck_eval "$(_ck_new "$path" 'total = 1')")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(_floor_of "$out" money-invoices)" ask || { echo "  $path"; return 1; }
    [ "$(jq -r .call <<<"$out")" != land ] || { echo "$path: a money document called land"; return 1; }
  done <<'EOF'
src/billing/receipt.ts
src/payments/receipts/render.ts
src/orders/receipt_email.py
src/stripe/receipt.ts
app/checkout/receipt.tsx
shop/receipts/list.ts
pos/receipt.py
accounting/receipts/q1.csv
payments/run/receipt.ts
shop/delivery/receipt.ts
templates/receipt.html
lib/receipt_store.py
src/invoices/list.ts
web/templates/invoice.html
src/spend/ledger.rs
src/payroll/run.ts
EOF
}
test_r2_content_floors_do_not_read_a_machine_written_file_beside_its_own_builds_source() {
  local line pair out
  line="$(_ck_bundle_line)"
  # <machine-written file>=<the source of the same build the change also changes>
  for pair in "$_CK_BUNDLE=web/app/src/main.ts" "$_CK_BUNDLE=web/app/vite.config.ts" dist/app.js=src/main.ts \
      apps/a/dist/x.js=apps/a/src/y.ts web/app/dist/index.d.ts=web/app/src/main.ts \
      public/vendor.min.js=public/js/site.js public/site.min.css=public/site.js web/static/app.js.map=web/static/app.js; do
    out="$(_ck_eval "$(_ck_touch "${pair#*=}"; _ck_new "${pair%%=*}" "$line")")" || { echo "evaluate failed for $pair"; return 1; }
    assert_eq "$(_floor_of "$out" privacy-logs)" none || { echo "  $pair"; return 1; }
  done
  # the record keeps what the rule read: the file skipped, and the source that stood for it
  out="$(_ck_eval "$(_ck_touch web/app/src/main.ts; _ck_new "$_CK_BUNDLE" "$line")")" || return 1
  assert_eq "$(jq -c .machine_written <<<"$out")" \
    "{\"read\":0,\"skipped\":1,\"by\":[{\"file\":\"$_CK_BUNDLE\",\"source\":\"web/app/src/main.ts\"}]}" || return 1
  # every case that reads lines, not privacy-logs alone: a lockfile that
  # names a payment SDK's package, beside its manifest, is not a change to
  # charging. A workspace's Cargo.lock moves with a member crate's manifest.
  for pair in package-lock.json=package.json web/yarn.lock=web/package.json rust/Cargo.lock=rust/Cargo.toml \
      rust/Cargo.lock=rust/crates/widget-queue/Cargo.toml go.sum=go.mod api/uv.lock=api/pyproject.toml; do
    out="$(_ck_eval "$(_ck_touch "${pair#*=}"; _ck_new "${pair%%=*}" "$_CK_SDK_LOCK")")" || return 1
    assert_eq "$(jq -c '[.floors[].case]' <<<"$out")" '[]' || { echo "  $pair"; return 1; }
  done
}
test_r2_machine_written_file_with_no_source_change_of_its_build_is_read_in_full() {
  local line other pair out
  line="$(_ck_bundle_line)"
  # a bundle edited by hand beside only a doc change; beside another app's
  # source change; beside its own app's test, which is no code file; beside
  # another machine-written file of its app; beside a code file above its
  # app's folder; and alone
  for other in docs/guide.md web/site/src/main.ts web/app/src/main.test.ts web/app/public/vendor.min.js \
      web/app/dist/assets/other.js web/server.ts ""; do
    out="$(_ck_eval "$([ -z "$other" ] || _ck_touch "$other"; _ck_new "$_CK_BUNDLE" "$line")")" || return 1
    assert_eq "$(_floor_of "$out" privacy-logs)" ask || { echo "  beside ${other:-nothing}"; return 1; }
  done
  out="$(_ck_eval "$(_ck_touch apps/b/src/y.ts; _ck_new apps/a/dist/x.js "$line")")" || return 1
  assert_eq "$(_floor_of "$out" privacy-logs)" ask || return 1
  out="$(_ck_eval "$(_ck_touch src/main.ts; _ck_new public/vendor.min.js "$line")")" || return 1
  assert_eq "$(_floor_of "$out" privacy-logs)" ask || return 1
  # each file is decided on its own: one app's bundle beside its source is
  # skipped, another app's bundle in the same change is read
  out="$(_ck_eval "$(_ck_touch web/app/src/main.ts; _ck_new "$_CK_BUNDLE" "$line"; _ck_new web/site/dist/site.js "$line")")" || return 1
  assert_eq "$(jq -c '[.floors[] | select(.case == "privacy-logs") | .evidence[].file] | unique' <<<"$out")" '["web/site/dist/site.js"]' || return 1
  assert_eq "$(jq -c '.machine_written | [.read, .skipped, .by[0].file]' <<<"$out")" "[1,1,\"$_CK_BUNDLE\"]" || return 1
  # a lockfile beside only an unrelated source change or only a doc, beside
  # another manager's manifest, beside a manifest in another directory,
  # above it or (Cargo's apart) below it, and alone: read, and it fires as
  # r1 would
  for pair in package-lock.json=src/main.ts package-lock.json=docs/guide.md package-lock.json=Cargo.toml go.sum=package.json \
      web/yarn.lock=package.json rust/crates/widget-queue/Cargo.lock=rust/Cargo.toml \
      web/package-lock.json=web/packages/ui/package.json rust/Cargo.lock=; do
    out="$(_ck_eval "$([ -z "${pair#*=}" ] || _ck_touch "${pair#*=}"; _ck_new "${pair%%=*}" "$_CK_SDK_LOCK")")" || return 1
    assert_eq "$(_floor_of "$out" money-charge)" ask || { echo "  $pair"; return 1; }
  done
}
test_r2_content_floors_still_read_source_and_path_floors_still_see_build_output() {
  local line path out key
  line="$(_ck_bundle_line)"
  # the same line in a source file is the change's own - and so it is in a
  # build/ directory (build scripts are written by hand), in a file or a
  # directory merely named like dist, and in a .lock file that is no
  # package manager's: none of these is machine-written
  for path in src/render/runtime.js web/build/app.js tools/dist.js web/dist-old/app.js ops/deploy.lock; do
    out="$(_ck_eval "$(_ck_touch src/main.ts; _ck_new "$path" "$line")")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(_floor_of "$out" privacy-logs)" ask || { echo "  $path"; return 1; }
  done
  # and so it is in a file under a dist/ directory that no bundler writes: a
  # source file that merely lives there, read whatever else the change holds
  for path in src/dist/x.py cmd/dist/main.go lib/dist/util.rs web/app/dist/main.ts web/app/dist/run.sh web/app/dist/data.json; do
    out="$(_ck_eval "$(_ck_touch "${path%%dist/*}main.ts"; _ck_new "$path" "$line")")" || { echo "evaluate failed for $path"; return 1; }
    assert_eq "$(jq -c '[.machine_written, [.floors[] | select(.case == "privacy-logs") | .floor]]' <<<"$out")" \
      '[{"read":0,"skipped":0,"by":[]},["ask"]]' || { echo "  $path"; return 1; }
  done
  # a change still reads its own files: the line in a source file beside
  # the bundle it was built into fires, on the source file alone
  out="$(_ck_eval "$(_ck_new web/app/src/runtime.js "$line"; _ck_new "$_CK_BUNDLE" "$line")")" || return 1
  assert_eq "$(jq -c '[.floors[] | select(.case == "privacy-logs") | .evidence[].file] | unique' <<<"$out")" '["web/app/src/runtime.js"]' || return 1
  # a path floor is about where a file is: a UI file under dist/ beside its
  # source is still a UI change, and a billing path is still money
  out="$(_ck_eval "$(_ck_touch web/app/src/main.ts; _ck_new web/app/dist/index.html '<div id="root"></div>')")" || return 1
  assert_eq "$(jq -c '[.floors[] | select(.case == "ui-no-qa") | .evidence[].file]' <<<"$out")" '["web/app/dist/index.html"]' || return 1
  out="$(_ck_eval "$(_ck_touch src/main.ts; _ck_new dist/billing/charge.js 'export const x = 1;')")" || return 1
  assert_eq "$(_floor_of "$out" money-charge)" ask || return 1
  # and a literal secret is a block wherever it is written, in a skipped file too
  key="gh""p_$(printf 'a%.0s' {1..36})"
  out="$(_ck_eval "$(_ck_touch web/app/src/main.ts; _ck_new "$_CK_BUNDLE" "const t=\"$key\";")")" || return 1
  assert_eq "$(jq -c '[.machine_written.skipped, [.floors[] | select(.case == "access-secret-literal") | .floor]]' <<<"$out")" '[1,["block"]]' || return 1
}

# ----------------------------------------------------------------- rules r6
# THE CAP IS SPENT ON THE FILES THE RULES READ. A generated bundle listed
# before a change's sources (git lists dist/ before src/) is
# left out before the cut, so the sources after it are read, its lines fire
# nothing, and the cut is not a truncation.
test_r6_the_cap_is_spent_on_the_files_read_so_sources_after_a_bundle_are_read() {
  local line out
  line="$(_ck_bundle_line)"
  out="$(_ck_eval "$(_ck_new "$_CK_BUNDLE" "$line"; _ck_touch web/app/src/main.ts; _ck_new web/app/src/main.test.ts 'it("main", () => {});')" '{}' null null '[]' null 1200)" || return 1
  assert_eq "$(_floor_of "$out" privacy-logs)" none || return 1
  assert_eq "$(_floor_of "$out" unscanned)" none || return 1
  assert_eq "$(jq -c '[.machine_written.read, .machine_written.skipped, .signals.files, .signals.code_files]' <<<"$out")" '[0,1,3,1]' || return 1
}
# A SOURCE CHANGE OVER THE CAP STILL FIRES unscanned, beside a skipped bundle: the source's own text is cut.
test_r6_a_source_change_over_the_cap_still_fires_unscanned() {
  local big=() i out
  for i in $(seq 1 60); do big+=("export const line$i = $i;"); done
  out="$(_ck_eval "$(_ck_new "$_CK_BUNDLE" "$(_ck_bundle_line)"; _ck_new web/app/src/main.ts "${big[@]}")" '{}' null null '[]' null 600)" || return 1
  assert_eq "$(_floor_of "$out" unscanned)" ask || return 1
  assert_eq "$(jq -c '.machine_written.skipped' <<<"$out")" 1 || return 1
}
# A CHANGE OF GENERATED FILES ONLY IS READ IN FULL: no source of its build is in the change, so nothing is skipped; a cap over it is a cut.
test_r6_a_change_of_generated_files_only_is_read_in_full() {
  local line out
  line="$(_ck_bundle_line)"
  out="$(_ck_eval "$(_ck_new "$_CK_BUNDLE" "$line")")" || return 1
  assert_eq "$(jq -c .machine_written <<<"$out")" '{"read":1,"skipped":0,"by":[]}' || return 1
  assert_eq "$(_floor_of "$out" privacy-logs)" ask || return 1
  out="$(_ck_eval "$(_ck_new "$_CK_BUNDLE" "$line")" '{}' null null '[]' null 1200)" || return 1
  assert_eq "$(_floor_of "$out" unscanned)" ask || return 1
}
test_r2_untested_area_counts_a_crates_integration_tests_and_the_changes_own_tests() {
  local out
  # the live case, whole
  out="$(_ck_eval "$(_ck_crate_src; _ck_crate_it; _ck_crate_suite)" '{}' null null "$_CK_CRATES")" || return 1
  assert_eq "$(_ck_untested "$out")" none || return 1
  # each on its own: the crate's integration test, added by the change
  out="$(_ck_eval "$(_ck_crate_src; _ck_crate_it)" '{}' null null "$_CK_CRATES")" || return 1
  assert_eq "$(_ck_untested "$out")" none || return 1
  # or already there at the base, where it is known to declare a test
  out="$(_ck_eval "$(_ck_crate_src)" '{}' null null "$(jq -c '. + ["rust/crates/widget-pipeline/tests/check.rs"]' <<<"$_CK_CRATES")" \
    '{"tests": ["rust/crates/widget-pipeline/tests/check.rs"]}')" || return 1
  assert_eq "$(_ck_untested "$out")" none || return 1
  # or a test the change adds that is in a suite named for the crate: a new suite, or a new test in one
  out="$(_ck_eval "$(_ck_crate_src; _ck_crate_suite)" '{}' null null "$_CK_CRATES")" || return 1
  assert_eq "$(_ck_untested "$out")" none || return 1
  out="$(_ck_eval "$(_ck_crate_src; _ck_mod tests/pipeline-steps.test.sh ' }' '+test_steps_refuse_a_bad_step() {' '+  assert_eq "$(steps bad)" refused' '+}')" '{}' null null "$_CK_CRATES")" || return 1
  assert_eq "$(_ck_untested "$out")" none || return 1
  # the same for a module that is a directory
  out="$(_ck_eval "$(_ck_new tools/planner/tally.py 'x = 1'; _ck_mod tests/planner.test.sh ' }' '+test_plans_tally() {' '+  assert_eq "$(tally)" 1' '+}')")" || return 1
  assert_eq "$(_ck_untested "$out")" none || return 1
}
test_r2_untested_area_still_fires_when_the_changes_tests_are_for_another_area() {
  local out suite want="no test names rust/crates/widget-pipeline/src/cli.rs, rust/crates/widget-pipeline/src/secret.rs"
  # another crate's integration test and an unrelated suite, both added by the change
  out="$(_ck_eval "$(_ck_crate_src; _ck_new rust/crates/widget-queue/tests/check.rs '#[test]' 'fn queues() { assert!(true); }'
    _ck_new tests/other.test.sh 'test_other() {' '  assert_eq 1 1' '}')" '{}' null null "$_CK_CRATES")" || return 1
  assert_eq "$(_ck_untested "$out")" "$want" || return 1
  assert_eq "$(jq -r '"\(.band) \(.call)"' <<<"$out")" "land ask" || return 1
  # no test in the change at all
  out="$(_ck_eval "$(_ck_crate_src)" '{}' null null "$_CK_CRATES")" || return 1
  assert_eq "$(_ck_untested "$out")" "$want" || return 1
  # the crate's suite at the base, which the change does not touch, does not
  # say this change was tested
  out="$(_ck_eval "$(_ck_crate_src)" '{}' null null "$(jq -c '. + ["tests/pipeline.test.sh"]' <<<"$_CK_CRATES")")" || return 1
  assert_eq "$(_ck_untested "$out")" "$want" || return 1
  # nor does a suite the change makes or touches without adding a test to
  # it: an empty new file, one that gains a comment, one whose test changes
  for suite in "$(_ck_new tests/pipeline.test.sh '# ')" "$(_ck_new tests/pipeline-zzz.test.sh '# to do')" \
      "$(_ck_mod tests/pipeline.test.sh ' test_steps() {' '+  # checks the steps' ' }')" \
      "$(_ck_mod tests/pipeline-steps.test.sh ' test_steps() {' '-  assert_eq "$(steps)" 1' '+  assert_eq "$(steps)" 2' ' }')" \
      "$(_ck_mod tests/pipeline.test.sh '-test_steps() {' '+test_the_steps() {' '   assert_eq "$(steps)" 2')"; do
    out="$(_ck_eval "$(_ck_crate_src; printf '%s\n' "$suite")" '{}' null null "$_CK_CRATES")" || return 1
    assert_eq "$(_ck_untested "$out")" "$want" || { echo "  ${suite%%$'\n'*}"; return 1; }
  done
  # a crate's helper is no integration test, whatever it holds (cargo's own
  # rule: common.rs, mod.rs, main.rs, and anything in a subdirectory of
  # tests/); nor is an integration test the change adds with no test in it
  for suite in tests/common.rs tests/mod.rs tests/main.rs tests/common/mod.rs tests/support/check.rs; do
    out="$(_ck_eval "$(_ck_crate_src; _ck_new "rust/crates/widget-pipeline/$suite" '#[test]' 'fn helps() { assert!(true); }')" '{}' null null "$_CK_CRATES")" || return 1
    assert_eq "$(_ck_untested "$out")" "$want" || { echo "  $suite"; return 1; }
  done
  out="$(_ck_eval "$(_ck_crate_src; _ck_new rust/crates/widget-pipeline/tests/check.rs '// to do')" '{}' null null "$_CK_CRATES")" || return 1
  assert_eq "$(_ck_untested "$out")" "$want" || return 1
  # nor one at the base that is not known to declare a test: its path alone
  # says nothing, and neither does a helper that does
  out="$(_ck_eval "$(_ck_crate_src)" '{}' null null "$(jq -c '. + ["rust/crates/widget-pipeline/tests/check.rs"]' <<<"$_CK_CRATES")")" || return 1
  assert_eq "$(_ck_untested "$out")" "$want" || return 1
  out="$(_ck_eval "$(_ck_crate_src)" '{}' null null "$(jq -c '. + ["rust/crates/widget-pipeline/tests/common.rs"]' <<<"$_CK_CRATES")" \
    '{"tests": ["rust/crates/widget-pipeline/tests/common.rs"]}')" || return 1
  assert_eq "$(_ck_untested "$out")" "$want" || return 1
  # a test named for a directory that only holds code (lib, src, tools) names no module
  out="$(_ck_eval "$(_ck_new lib/tally.sh 'x=1'; _ck_new tests/lib.test.sh 'test_lib() {' '  assert_eq 1 1' '}')")" || return 1
  assert_eq "$(_ck_untested "$out")" "no test names lib/tally.sh" || return 1
  # src/ and tests/ side by side with no Cargo.toml are no crate
  out="$(_ck_eval "$(_ck_new svc/src/tally.rs 'fn tally() {}'; _ck_new svc/tests/check.rs '#[test]' 'fn checks() { assert!(true); }')")" || return 1
  assert_eq "$(_ck_untested "$out")" "no test names svc/src/tally.rs" || return 1
}
