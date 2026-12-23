# shellcheck shell=bash
# The open PRs' preview (lib/checkpoint.sh checkpoint_preview_repo, tools/checkpoint/checkpoint.py preview): the call and the
# UI files of each open PR's head, from a real checkout and real refs/pull heads. One fetch per repo; a head the forge cannot
# give fails its PR alone; nothing is recorded and no branch moves.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/checkpoint.sh"

# A repo with main, PR 7 (a screen file added), PR 8 (a non-screen file changed), and a clone that holds neither PR's head.
_pv_ws() {
  T="$(mktemp -d)"; mkdir -p "$T/repos" "$T/.cel/checkpoint"
  local W="$T/work"
  git init -q --bare "$T/origin.git"
  git init -q -b main "$W"
  git -C "$W" config user.email t@example.com; git -C "$W" config user.name t
  mkdir -p "$W/src/screens" "$W/tests" "$W/.cel/checkpoint"
  printf 'export const app = 1;\n' > "$W/src/app.ts"
  printf 'it("app", () => {});\n' > "$W/tests/app.test.ts"
  printf '{"tests": ["tests/**"]}\n' > "$W/.cel/checkpoint/rules.json"
  git -C "$W" add -A; git -C "$W" commit -qm base
  git -C "$W" push -q "$T/origin.git" main
  git -C "$W" checkout -qb screen
  printf 'export function Page() { return 1; }\n' > "$W/src/screens/Page.tsx"
  git -C "$W" add -A; git -C "$W" commit -qm screen
  git -C "$W" push -q "$T/origin.git" screen:refs/pull/7/head
  git -C "$W" checkout -q main; git -C "$W" checkout -qb plain
  printf 'export const app = 2;\n' > "$W/src/app.ts"
  git -C "$W" add -A; git -C "$W" commit -qm plain
  git -C "$W" push -q "$T/origin.git" plain:refs/pull/8/head
  git clone -q "$T/origin.git" "$T/repos/widget"
  HEAD7="$(git -C "$W" rev-parse screen)"; HEAD8="$(git -C "$W" rev-parse plain)"
  ITEMS="$(jq -nc --arg a "$HEAD7" --arg b "$HEAD8" '[{number: 7, head: $a, base: "main"}, {number: 8, head: $b, base: "main"}, {number: 9, head: ("e" * 40), base: "main"}]')"
}

test_preview_calls_a_screen_pr_from_its_changed_files_and_says_what_it_left_out() {
  _pv_ws
  local out; out="$(checkpoint_preview_repo "$T" widget "$ITEMS")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.prs["7"].ui_paths | join(",")' <<<"$out")" "src/screens/Page.tsx" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.prs["7"].call | test("^(land|ask|block)$")' <<<"$out")" true || { rm -rf "$T"; return 1; }
  jq -r '.prs["7"].note' <<<"$out" | grep -q "Checks, reviews, QA and who wrote it are not included" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# QA was not looked for, which is not the same as there being none: the preview asks for no QA result as though it were
# missing, and says the real check will want one. The real call on the same change keeps its floor.
test_preview_of_a_screen_pr_says_qa_was_not_read_and_floors_nothing_for_it() {
  _pv_ws
  local out; out="$(checkpoint_preview_repo "$T" widget "$ITEMS")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.prs["7"].floors[].case] | index("ui-no-qa")' <<<"$out")" null || { rm -rf "$T"; return 1; }
  jq -r '.prs["7"].note' <<<"$out" | grep -q "the real check will also want a QA result" || { echo "$out"; rm -rf "$T"; return 1; }
  jq -r '.prs["8"].note' <<<"$out" | grep -q "QA result" && { echo "a PR with no screen speaks of a QA result: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.prs["7"].unread | index("who wrote it") != null' <<<"$out")" true || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_preview_of_a_pr_that_changes_no_screen_has_no_ui_files() {
  _pv_ws
  local out; out="$(checkpoint_preview_repo "$T" widget "$ITEMS")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.prs["8"].ui_files' <<<"$out")" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_preview_writes_no_record_and_moves_no_branch() {
  _pv_ws
  local before after refs_before refs_after
  # main moves on the forge meanwhile: the preview reads the new main, and leaves this checkout's own view of it as it was
  git -C "$T/work" checkout -q main; git -C "$T/work" commit -q --allow-empty -m "main moves"; git -C "$T/work" push -q "$T/origin.git" main
  before="$(find "$T/.cel" -type f | sort)"
  refs_before="$(git -C "$T/repos/widget" for-each-ref --format='%(refname) %(objectname)' refs/heads refs/remotes)"
  checkpoint_preview_repo "$T" widget "$ITEMS" >/dev/null || { rm -rf "$T"; return 1; }
  after="$(find "$T/.cel" -type f | sort)"
  refs_after="$(git -C "$T/repos/widget" for-each-ref --format='%(refname) %(objectname)' refs/heads refs/remotes)"
  assert_eq "$after" "$before" || { rm -rf "$T"; return 1; }
  assert_eq "$refs_after" "$refs_before" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$T/repos/widget" for-each-ref refs/cel | wc -l | tr -d ' ')" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A landing's own call (checkpoint_evaluate) holds refs/cel/checkpoint/pull-<n> while it judges; a preview of the same PR that
# runs and ends meanwhile must leave it there.
test_preview_leaves_a_landings_own_refs_alone() {
  _pv_ws
  local r="$T/repos/widget"
  git -C "$r" fetch -q origin "+refs/pull/7/head:refs/cel/checkpoint/pull-7"
  git -C "$r" update-ref refs/cel/checkpoint/base-main refs/remotes/origin/main
  checkpoint_preview_repo "$T" widget "$ITEMS" >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$r" for-each-ref --format='%(refname)' refs/cel | tr '\n' ' ')" "refs/cel/checkpoint/base-main refs/cel/checkpoint/pull-7 " || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_preview_fetches_the_repo_once_and_a_head_the_forge_lacks_fails_its_pr_alone() {
  _pv_ws
  local out trace fetches
  trace="$T/trace"
  out="$(GIT_TRACE="$trace" checkpoint_preview_repo "$T" widget "$ITEMS")" || { rm -rf "$T"; return 1; }
  fetches="$(grep -c 'git fetch ' "$trace" || true)"
  assert_eq "$fetches" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.prs["9"].error | length > 0' <<<"$out")" true || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.prs["7"].ui_files' <<<"$out")" 1 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
