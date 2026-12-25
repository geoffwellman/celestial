# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/checkpoint-risk-helpers.sh"

# A CARD WHOSE LINE GIVES NO REASON, AND WHOSE CALL NOW GIVES NONE, KEEPS THE REASON ITS
# TEXT ALREADY SHOWS: a later run does not drop the sentence the owner reads.
test_risk_card_with_no_reason_on_its_line_keeps_the_reason_its_text_shows() {
  _nd_ws
  local floors sentence="It is asked about because a sensitive signal tripped the check and it merged unchanged."
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 86 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 86 land "landed unchanged" true
  _bk_gh_list '[{"number":86,"title":"Refund path","state":"OPEN","body":"Refunds."}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count "$sentence")" 1 || { echo "the card was not filed with its reason"; rm -rf "$T"; return 1; }
  # The card line says no reason, and the call no longer reads as sensitive.
  jq -c 'if .kind == "card" then .why = null elif .kind == "call" then .floors = [] else . end' \
    "$T/.cel/checkpoint/bundle.jsonl" > "$T/bundle.tmp" && mv -f "$T/bundle.tmp" "$T/.cel/checkpoint/bundle.jsonl" \
    || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count "$sentence")" 1 || { echo "a later run dropped the reason the owner reads"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN EXPLANATION'S EDGES: a first sentence longer than the whole allowance is cut at a word and says so (the call is not
# failed for it); a sentence that begins "The diff adds" is about the change and kept; "The diff is whole" is dropped.
test_risk_explanation_keeps_an_overlong_first_sentence_cut_and_a_sentence_about_the_diffs_content() {
  local long out
  long="This PR $(printf 'changes refunds %.0s' $(seq 1 80))end."
  out="$(jq -nc --arg a "$(jq -nc --arg e "$long" '{explanation: $e, touches: []}')" '{answer: $a, row: {floors: [], signals: {}}}' \
    | python3 "$CEL_ROOT/tools/checkpoint/explain.py" parse)" || { echo "an over-long first sentence was refused"; return 1; }
  [ "$(jq -r '.explanation | length' <<<"$out")" -le 900 ] || { echo "longer than 900: $out"; return 1; }
  [[ "$(jq -r .explanation <<<"$out")" =~ (changes|refunds)…$ ]] || { echo "not cut at a word with an ellipsis: $out"; return 1; }
  out="$(jq -nc --arg a "$(jq -nc '{explanation: "The diff is whole. The diff adds a refunds table.", touches: []}')" '{answer: $a, row: {floors: [], signals: {}}}' \
    | python3 "$CEL_ROOT/tools/checkpoint/explain.py" parse)" || { echo "parse refused"; return 1; }
  assert_eq "$(jq -r .explanation <<<"$out")" "The diff adds a refunds table." || { echo "$out"; return 1; }
}

test_risk_model_touch_is_one_short_line_ending_at_a_clause() {
  local long stored out t
  long="rust/crates/cel-pipeline/src/run.rs: run show/list JSON now exports the run's event log bodies stripped , each step's takes, returns, rules and limits, and each step's output is kept whole, with its rules"
  out="$(_pt_parse "$long")" || { echo "the answer was refused"; return 1; }
  t="$(jq -r '.[0].what' <<<"$out")"
  case "$t" in "rust/crates/cel-pipeline/src/run.rs - "*) ;; *) echo "not file - why: $t"; return 1 ;; esac
  _pt_check "$t" || return 1
  assert_eq "$(jq 'length' <<<"$out")" 1 || return 1
  # The same touch as a stored explanation keeps (the card re-derives it at render time): a 160-character cut from before.
  stored="rust/crates/cel-pipeline/src/run.rs: run show/list JSON now exports the run's event log bodies stripped , each step's takes, returns, rules and limits, and..."
  out="$(jq -nc --arg w "$stored" '{row: {floors: [], signals: {}}, touches: [{kind: "data", what: $w}]}' | python3 "$CEL_ROOT/tools/checkpoint/explain.py" card | jq -c .touches)" || return 1
  t="$(jq -r '.[0].what' <<<"$out")"
  case "$t" in "rust/crates/cel-pipeline/src/run.rs - "*) ;; *) echo "stored touch not re-derived: $t"; return 1 ;; esac
  _pt_check "$t" || return 1
  # A touch with no file is kept as it is; a short file touch is read as file - why.
  assert_eq "$(_pt_parse "the charge helper config" | jq -r '.[0].what')" "the charge helper config" || return 1
  assert_eq "$(_pt_parse "src/billing/refund.ts: the fee cap" | jq -r '.[0].what')" "src/billing/refund.ts - the fee cap" || return 1
  # An early clause boundary does not throw the why away: the cut keeps most of the room.
  t="$(_pt_parse "src/billing/price.ts - changes the price, which every customer on the annual plan pays when their renewal runs at month end and so on" | jq -r '.[0].what')"
  [ "${#t}" -ge 70 ] || { echo "the why was thrown away at an early clause: $t"; return 1; }
  _pt_check "$t" || return 1
  # A setting key or an extensionless file is the head too, and keeps its why.
  for long in "expo.name - the app name shown on the store page and on every user's home screen after the next store release goes out" \
              "Dockerfile - installs the toolchain into the base image that every sandbox in every product starts from, which is large"; do
    t="$(_pt_parse "$long" | jq -r '.[0].what')"
    case "$t" in "${long%% - *} - "*) ;; *) echo "not head - why: $t"; return 1 ;; esac
    [ "${#t}" -ge 70 ] || { echo "the why was thrown away: $t"; return 1; }
    _pt_check "$t" || return 1
  done
}

# A PR OUTSIDE THE LIST READ GETS ITS TITLE AND FIRST LINE FROM ITS OWN VIEW: the forge's
# list holds the newest PRs only, so an older PR a card is about can be missing from it. Its
# own view is read (once, and kept), and the card says what the PR did, not "could not be read".
test_risk_card_for_a_pr_outside_the_list_read_gets_its_title_from_its_own_view() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 89 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 89 land "landed unchanged" true
  _bk_gh_view '[{"number":90,"title":"Newer","state":"OPEN","body":"Newer body."}]' \
    '{"number":89,"title":"Older path","state":"OPEN","body":"Older body.\n\nThe rest."}'
  checkpoint_label_tick "$T" >/dev/null 2>&1
  assert_eq "$(_bk_count 'widget#89 "Older path"')" 1 || { echo "the card has no title from its own view"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_title_summary 89)" "Older body." || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'could not be read')" 0 || { rm -rf "$T"; return 1; }
  local views
  views="$(grep -c '^pr view' "$T/gh.log")"
  checkpoint_label_tick "$T" >/dev/null 2>&1
  assert_eq "$(grep -c '^pr view' "$T/gh.log")" "$views" || { echo "its own view was read again"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A UI PR OUTSIDE THE FORGE'S NEWEST-PRS LIST KEEPS ITS OWN SCREENSHOTS AND VIDEO: its view carries
# the description, so the media that description links are read from the view as they are from the
# list, and its card shows them.
test_risk_ui_card_for_a_pr_outside_the_list_shows_the_media_of_its_own_view() {
  _nd_ws
  local floors d
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 89 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme." 2
  _nd_outcome 89 land "landed unchanged" true
  _bk_gh_view '[{"number":90,"title":"Newer","state":"OPEN","body":"Newer body."}]' \
    '{"number":89,"title":"Settings page gets a dark scheme","state":"OPEN","url":"https://github.com/someone/widget/pull/89","body":"Adds a dark colour scheme.\n\n![settings](https://example.invalid/shots/settings.png)\n\nDemo: https://example.invalid/demo.mp4"}'
  checkpoint_label_tick "$T" >/dev/null 2>&1
  d="$(_bk_card 'widget#89 ')"
  assert_eq "$(jq -c '.prs[0].media' <<<"$d")" \
    '[{"kind":"image","url":"https://example.invalid/shots/settings.png","inline":false},{"kind":"video","url":"https://example.invalid/demo.mp4","inline":false}]' \
    || { echo "$d"; rm -rf "$T"; return 1; }
  assert_contains "$(jq -r .happened <<<"$d")" "- https://example.invalid/demo.mp4" || { echo "$d"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A PR WITH AN EMPTY DESCRIPTION IS KEPT AS READ: read on its own, its title record keeps an
# empty first line (not "could not be read"), and it is never read again.
test_risk_a_pr_with_an_empty_description_is_kept_as_read_and_not_read_again() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 92 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 92 land "landed unchanged" true
  _bk_gh_view '[{"number":93,"title":"Newer","state":"OPEN","body":"Newer body."}]' \
    '{"number":92,"title":"Bare path","state":"OPEN","url":"https://github.com/someone/widget/pull/92","body":""}'
  checkpoint_label_tick "$T" >/dev/null 2>&1
  assert_eq "$(_bk_title_summary 92)" "" || { echo "$(_bk_card 'widget#92 ' | jq -r .happened)"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'could not be read')" 0 || { rm -rf "$T"; return 1; }
  local views
  views="$(grep -c '^pr view' "$T/gh.log")"
  checkpoint_label_tick "$T" >/dev/null 2>&1
  assert_eq "$(grep -c '^pr view' "$T/gh.log")" "$views" || { echo "the empty description was read again"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A TITLE RECORD AN OLDER RELEASE KEPT WITH NO FIRST LINE (a Forgejo PR's body was not read
# then, so it was kept as read with no description) IS READ AGAIN ONCE: the next run reads the
# PR, and its title record keeps the first line.
test_risk_an_older_title_record_with_no_first_line_is_read_again_once() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 94 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 94 land "landed unchanged" true
  _bk_gh_list '[]'
  checkpoint_label_tick "$T" >/dev/null 2>&1
  printf '%s\n' '{"kind":"title","repo":"widget","pr":94,"title":"Gadget path","summary":"","at":"2026-12-08T00:00:00Z"}' \
    >> "$T/.cel/checkpoint/bundle.jsonl"
  _bk_gh_list '[{"number":94,"title":"Gadget path","state":"OPEN","body":"Real first line.\n\nMore."}]'
  checkpoint_label_tick "$T" >/dev/null 2>&1
  assert_eq "$(_bk_title_summary 94)" "Real first line." || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'could not be read')" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LEGACY TITLE RECORD THAT HAS A FIRST LINE IS TRUSTED FOR ITS TITLE AND FIRST LINE: its PR is read
# again only for the address and media a card now needs, and a forge that cannot be read does not
# degrade its card.
test_risk_a_legacy_title_record_with_a_first_line_is_kept_and_not_degraded() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 97 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 97 land "landed unchanged" true
  printf '%s\n' '{"kind":"title","repo":"widget","pr":97,"title":"Gadget path","summary":"Real first line.","at":"2026-12-08T00:00:00Z"}' \
    >> "$T/.cel/checkpoint/bundle.jsonl"
  _bk_gh_list '[]'
  checkpoint_label_tick "$T" >/dev/null 2>&1
  assert_eq "$(_bk_title_summary 97)" "Real first line." || { echo "$(_bk_card 'widget#97 ' | jq -r .happened)"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'could not be read')" 0 || { rm -rf "$T"; return 1; }
  assert_contains "$(_bk_card 'widget#97 ' | jq -r .happened)" 'widget#97 "Gadget path"' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LEGACY TITLE RECORD WITH NO FIRST LINE (kept by a release that did not read a forge's body)
# does not lose its title when the forge cannot be read: the card still shows the title, and the
# forge's failure keeps no new read of the PR - the legacy record is the only one.
test_risk_a_legacy_title_record_with_no_first_line_keeps_its_title_when_the_forge_fails() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 98 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 98 land "landed unchanged" true
  printf '%s\n' '{"kind":"title","repo":"widget","pr":98,"title":"Gadget path","summary":"","at":"2026-12-08T00:00:00Z"}' \
    >> "$T/.cel/checkpoint/bundle.jsonl"
  _bk_gh_list '[]'
  checkpoint_label_tick "$T" >/dev/null 2>&1
  assert_contains "$(_bk_card 'widget#98 ' | jq -r .happened)" 'widget#98 "Gadget path"' || { echo "$(_bk_card 'widget#98 ' | jq -r .happened)"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "title" and .pr == 98)' "$T/.cel/checkpoint/bundle.jsonl" | wc -l)" 1 || { echo "the failed forge read kept a title record"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_title_summary 98)" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A QUESTION THE OWNER HAS ANSWERED IS NOT REWRITTEN: a later run that can read its PR
# leaves it, and his answer, as they were.
test_risk_answered_card_is_not_rewritten_by_a_later_run() {
  _nd_ws
  local floors id
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 84 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 84 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  id="$(_bk_card 'widget#84 ' | jq -r .id)"
  _decide_answer_record "$(_decide_find "$id")" geoff 2 2 "" '{"via":"dashboard"}' >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  _bk_gh_list '[{"number":84,"title":"Settings page gets a dark scheme","state":"OPEN","body":"Adds a dark colour scheme."}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_open | jq length)" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "update")' "$T/inbox/bundled.jsonl" | wc -l)" 0 || { echo "an answered question was rewritten"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A SIGNAL NOT FOUND IN A DIFF THE STEP CUT SHORT IS NOT SAID TO BE ABSENT: the labelling
# step reads a diff up to its size cap, so a line past the cap is unread. The card says
# that no line of the part it read matches the signal, not that no line of the PR does.
test_risk_card_says_a_signal_is_not_in_the_part_of_a_large_diff_that_was_read() {
  _bk_git_ws "src/app/pay.ts=$(printf 'import { stripe } from "lib";\nconst model = "openrouter/x";')"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  _bk_old_record "$T/.cel/checkpoint/bundle.jsonl" || { rm -rf "$T"; return 1; }
  CEL_CHECKPOINT_LAND_MAX_DIFF=40 checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  local h
  h="$(_bk_card 'widget#7 ' | jq -r .happened)"
  assert_contains "$h" "(no line of the part of this PR's diff that could be read matches it)" || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c "no line of this PR's diff at this head matches it" <<<"$h")" 0 || { echo "$h"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A SKIPPED CARD LABELS NOTHING, AND ITS PR IS NOT ASKED AGAIN.
test_risk_a_skipped_card_labels_nothing_and_is_not_asked_again() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 75 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 75 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  _decide_answer_record "$(_decide_find "$(_lb_decisions | jq -r '.[0].id')")" geoff 2 4 "" '{"via":"dashboard"}' >/dev/null 2>&1 \
    || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  _nd_clock 2026-12-10T09:00:00Z
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { echo "the skipped PR was asked again"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A FIX OF A LANDED PR, ON THE BASE BRANCH, IS HOT-FIXED: a commit within 14 days
# of the landing that says it fixes the PR (a fix word and the PR's number) and
# touches a file the landing changed. A commit that does not name the PR is not
# one; the one that does is, and the land is then asked on its own card.
test_risk_a_fix_of_a_landed_pr_on_the_base_is_hot_fixed_and_asked() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  local W="$T/work"
  export CEL_INBOX_DIR="$T/inbox"; mkdir -p "$T/inbox"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  git -C "$W" checkout -q main && git -C "$W" merge -q --squash feature && git -C "$W" commit -qm "change (#7)"
  git -C "$W" push -q "$T/origin.git" main
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  printf 'export const app = 3;\n' > "$W/src/app.ts"
  git -C "$W" commit -qam "Fix the app value (#8)" -m "Unrelated tidy-up of the same file."
  git -C "$W" push -q "$T/origin.git" main
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -sr 'map(select(.kind == "outcome")) | last | .happened')" "landed unchanged" || { rm -rf "$T"; return 1; }
  printf 'export const app = 4;\n' > "$W/src/app.ts"
  git -C "$W" commit -qam "Fix the app value after #7" -m "Fixes #7: the value it set was wrong."
  git -C "$W" push -q "$T/origin.git" main
  _ck_age_marks
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -sr 'map(select(.kind == "outcome")) | last | "\(.outcome) \(.happened)"')" "ask hot-fixed" \
    || { rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '.[0].title // ""')" "Risk check: widget#7 at " || { rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ---------------------------- risk cards: the link, the screenshots, the explanation
# A CARD OPENS ITS PR AT THE HEAD THE CHECK JUDGED, AND SAYS SO FIRST: the link is the
# first line of what happened and the decision's PR link, pinned to that head.
test_risk_card_opens_its_pr_at_the_called_head_first() {
  _nd_ws
  local floors d link
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme."
  _nd_outcome 61 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '.[0]')"
  link="https://github.com/someone/widget/pull/61/files/$(_nd_head 61)"
  assert_eq "$(jq -r '.prs[0].url' <<<"$d")" "$link" || { echo "$d"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.happened | split("\n")[0]' <<<"$d")" \
    "Open the PR at the head the check judged ($(_nd_head 61 | cut -c1-12)): $link" || { echo "$d"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A UI PR'S CARD SHOWS ITS OWN SCREENSHOTS AND VIDEO: the images and video its PR body
# links come on the card's PR as media (the dashboard shows them inline), and the text
# names each one as a link.
test_risk_card_shows_the_screenshots_and_video_of_a_ui_pr() {
  _nd_ws
  local floors d
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme." 2
  _nd_outcome 61 land "landed unchanged" true
  _bk_gh_list '[{"number":61,"title":"Settings page gets a dark scheme","state":"OPEN","body":"Adds a dark colour scheme.\n\n![settings](https://example.invalid/shots/settings.png)\n\nDemo: https://example.invalid/demo.mp4"}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '.[0]')"
  assert_eq "$(jq -c '.prs[0].media' <<<"$d")" \
    '[{"kind":"image","url":"https://example.invalid/shots/settings.png","inline":false},{"kind":"video","url":"https://example.invalid/demo.mp4","inline":false}]' \
    || { echo "$d"; rm -rf "$T"; return 1; }
  assert_contains "$(jq -r .happened <<<"$d")" "Screenshots and video in the PR:" || { rm -rf "$T"; return 1; }
  assert_contains "$(jq -r .happened <<<"$d")" "- https://example.invalid/shots/settings.png" || { rm -rf "$T"; return 1; }
  assert_contains "$(jq -r .happened <<<"$d")" "- https://example.invalid/demo.mp4" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A UI PR WITH NO SCREENSHOTS OR VIDEO SAYS SO IN PLAIN WORDS; A PR THAT CHANGES NO UI
# HAS NO SUCH LINE.
test_risk_ui_card_without_images_says_so_and_a_non_ui_card_does_not() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme." 2
  _rk_call 62 2026-12-06T10:00:00Z block "$floors" "[]" "Refund wording" "Changes the refund text."
  _nd_outcome 61 land "landed unchanged" true
  _nd_outcome 62 land "landed unchanged" true
  _bk_gh_list '[{"number":61,"title":"Settings page gets a dark scheme","state":"OPEN","body":"Adds a dark colour scheme."},{"number":62,"title":"Refund wording","state":"OPEN","body":"Changes the refund text."}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_contains "$(_bk_card 'widget#61 ' | jq -r .happened)" "This PR has no screenshots or video." || { rm -rf "$T"; return 1; }
  case "$(_bk_card 'widget#62 ' | jq -r .happened)" in
    *creenshots*) echo "a non-UI card says so"; rm -rf "$T"; return 1 ;;
  esac
  rm -rf "$T"
}

# THE EXPLANATION IS WRITTEN FROM THE DIFF AT THE CALLED HEAD: the model is sent the change
# that head makes, and the card says what changed and names what it touches.
test_risk_card_says_what_changed_and_names_what_it_touches() {
  _bk_git_ws 'src/billing/charge.ts=import Stripe from "stripe";' 'src/app.ts=export const app = 2;'
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  _bk_old_record "$T/.cel/checkpoint/bundle.jsonl" || { rm -rf "$T"; return 1; }
  _nd_explain_answer '{"explanation": "The change adds a Stripe charge helper. Nothing else changes.", "touches": [{"kind": "settings", "what": "the charge helper config"}]}'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  local h; h="$(_bk_card 'widget#7 ' | jq -r .happened)"
  assert_contains "$h" "What changed: The change adds a Stripe charge helper. Nothing else changes." || { echo "$h"; rm -rf "$T"; return 1; }
  assert_contains "$h" "- money: src/billing/charge.ts (charging and refunds)" || { echo "$h"; rm -rf "$T"; return 1; }
  assert_contains "$h" "- settings: the charge helper config" || { echo "$h"; rm -rf "$T"; return 1; }
  # The log holds each request as one JSON line: the prompt, which carries the diff, is decoded before it is searched.
  grep -v '^--request--$' "$T/explain.log" | jq -r '.messages[0].content' | grep -qF 'import Stripe from "stripe";' \
    || { echo "the model was not sent the change"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CARD WHOSE EXPLANATION CANNOT BE MADE IS NOT FILED: an unreachable model files nothing,
# the step says so once a run, and the next run, with the model back, files the card.
test_risk_model_unreachable_files_no_card_says_so_once_and_retries() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme."
  _nd_outcome 61 land "landed unchanged" true
  _nd_explainer down
  checkpoint_label_tick "$T" > "$T/run1.out" 2>&1 || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" > "$T/run2.out" 2>&1 || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 0 || { echo "a card with no explanation was filed"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'explanation' "$T/run1.out")" 1 || { cat "$T/run1.out"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'explanation' "$T/run2.out")" 1 || { cat "$T/run2.out"; rm -rf "$T"; return 1; }
  _nd_explainer
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { echo "the call was not retried"; rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '.[0].happened')" "What changed:" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A UI PR'S CARD WAITS UNTIL THE FORGE SAYS WHETHER THE PR HAS SCREENSHOTS OR VIDEO: a run
# that cannot read the PR files nothing, and the next run that can files it with its line.
test_risk_ui_card_waits_until_the_forge_reads_its_images() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme." 2
  _nd_outcome 61 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 0 || { echo "a UI card was filed before its images were read"; rm -rf "$T"; return 1; }
  _bk_gh_list '[{"number":61,"title":"Settings page gets a dark scheme","state":"OPEN","body":"Adds a dark colour scheme."}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '.[0].happened')" "This PR has no screenshots or video." || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CARD WITHOUT ITS PR'S LINK FILES NOTHING: a repo on Forgejo has no GitHub address to link, so its link is
# the forge's own PR address. Its card waits - its explanation already kept - until a run reads the forge and
# the forge names the PR; a run with no time for the forge files nothing.
test_risk_card_without_a_link_files_nothing_until_the_forge_names_the_pr() {
  _nd_ws
  local floors d link
  source "$CEL_ROOT/tests/lib/forgejo-stub.sh"; _forgejo_stub "$T"
  sed -i 's#^    url: git@github.com:someone/widget.git$#    url: git@forgejo.internal:geoff/gizmo.git\n    forge: forgejo\n    host: http://forgejo.internal#' "$T/workspace.yaml"
  link="http://forgejo.internal/geoff/gizmo/pulls/31"
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 31 2026-11-01T10:00:00Z block "$floors" "[]" "" ""
  _nd_outcome 31 land "landed unchanged" true
  _nd_seed_explanations
  CEL_CHECKPOINT_EXPLAIN_BUDGET=0 checkpoint_label_tick "$T" "$((EPOCHSECONDS - 1))" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 0 || { echo "a card with no link was filed"; rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '.[0]')"
  assert_eq "$(jq -r '.prs[0].url' <<<"$d")" "$link" || { echo "$d"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.happened | split("\n")[0]' <<<"$d")" "Open the PR at the head the check judged ($(_nd_head 31 | cut -c1-12)): $link" \
    || { echo "$d"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE EXPLANATION'S KEY IS NOT IN CURL'S ARGV: the bearer key goes through a mode-600 header file, removed
# when curl returns.
test_risk_explanation_request_keeps_the_key_out_of_curl_argv() {
  _bk_git_ws 'src/billing/charge.ts=import Stripe from "stripe";' 'src/app.ts=export const app = 2;'
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  _bk_old_record "$T/.cel/checkpoint/bundle.jsonl" || { rm -rf "$T"; return 1; }
  unset CEL_CHECKPOINT_EXPLAIN_POST
  local key; key="sk-or-v1-$(printf 'k%.0s' {1..40})"
  mkdir -p "$T/bin"
  cat > "$T/bin/curl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/curl.argv"
for a in "\$@"; do case "\$a" in @*) [ "\$a" = "@-" ] || { printf '%s' "\${a#@}" > "$T/curl.hdrpath"; stat -c %a "\${a#@}" > "$T/curl.mode"; cat "\${a#@}" > "$T/curl.hdr"; } ;; esac; done
cat > /dev/null
cat "$T/explain.answer"
EOS
  chmod +x "$T/bin/curl"
  _nd_explain_answer '{"explanation": "The change adds a Stripe charge helper.", "touches": []}'
  PATH="$T/bin:$PATH" OPENROUTER_API_KEY="$key" checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { echo "no card"; rm -rf "$T"; return 1; }
  case "$(cat "$T/curl.argv")" in *"$key"*) echo "the key is in curl's argv"; rm -rf "$T"; return 1 ;; esac
  assert_eq "$(cat "$T/curl.mode")" 600 || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/curl.hdr")" "authorization: Bearer $key" || { rm -rf "$T"; return 1; }
  [ ! -e "$(cat "$T/curl.hdrpath")" ] || { echo "the header file was left behind"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE LABELLING DEADLINE DOES NOT STARVE EXPLANATIONS: outcomes and labels can use up the whole labelling
# deadline, and an ask is still explained and filed in that same run, on the explanation step's own time.
test_risk_explanation_has_its_own_time_after_the_labelling_deadline() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme."
  _nd_outcome 61 land "landed unchanged" true
  checkpoint_label_tick "$T" "$EPOCHSECONDS" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { echo "an ask was not filed when labelling ran out of time"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A SLICE TOO SHORT FOR A MODEL CALL IS NOT "THE MODEL IS DOWN": a timeout says it ran out of time and sets
# no down flag; a call is never started with less than the floor.
test_risk_model_timeout_says_out_of_time_and_is_not_down() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme."
  _nd_outcome 61 land "landed unchanged" true
  printf '#!/usr/bin/env bash\necho "--request--" >> "%s"\nexit 28\n' "$T/explain.log" > "$T/explain"
  chmod +x "$T/explain"; export CEL_CHECKPOINT_EXPLAIN_POST="$T/explain"
  checkpoint_label_tick "$T" > "$T/run.out" 2>&1 || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/run.out")" "ran out of time" || { cat "$T/run.out"; rm -rf "$T"; return 1; }
  case "$(cat "$T/run.out")" in *"did not answer"*) echo "a timeout said the model did not answer"; rm -rf "$T"; return 1 ;; esac
  _nd_explainer
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { echo "the next call was not tried after a timeout"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_risk_model_call_is_not_started_below_its_floor() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme."
  _nd_outcome 61 land "landed unchanged" true
  _nd_explainer
  CEL_CHECKPOINT_EXPLAIN_BUDGET=5 checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^--request--$' "$T/explain.log" 2>/dev/null || echo 0)" 0 || { echo "a call started below the floor"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE EXPLANATION REQUEST ASKS FOR DATA COLLECTION DENIED BY DEFAULT: the body the model receives says so.
test_risk_explanation_request_denies_data_collection_by_default() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme."
  _nd_outcome 61 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -v '^--request--$' "$T/explain.log" | jq -r '.provider.data_collection')" deny || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE TITLE READ OF AN ASK RUNS ON THE EXPLANATION BUDGET, NOT THE LABELLING DEADLINE: a UI PR's card needs its
# media from the forge, and a Forgejo repo's card needs its link from the forge; both are filed in a run whose
# labelling deadline is already gone.
test_risk_explanation_has_its_own_time_for_a_ui_pr_media() {
  _nd_ws
  local floors
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 62 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme." 2
  _nd_outcome 62 land "landed unchanged" true
  _bk_gh_list '[{"number":62,"title":"Settings page gets a dark scheme","state":"OPEN","body":"Adds a dark colour scheme.\n\n![settings](https://github.com/user-attachments/assets/abc)"}]'
  checkpoint_label_tick "$T" "$EPOCHSECONDS" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { echo "a UI card was not filed when labelling ran out of time"; rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '.[0].happened')" "Screenshots and video in the PR:" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_risk_explanation_has_its_own_time_for_a_forgejo_link() {
  _nd_ws
  local floors d link
  source "$CEL_ROOT/tests/lib/forgejo-stub.sh"; _forgejo_stub "$T"
  sed -i 's#^    url: git@github.com:someone/widget.git$#    url: git@forgejo.internal:geoff/gizmo.git\n    forge: forgejo\n    host: http://forgejo.internal#' "$T/workspace.yaml"
  link="http://forgejo.internal/geoff/gizmo/pulls/31"
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 31 2026-11-01T10:00:00Z block "$floors" "[]" "" ""
  _nd_outcome 31 land "landed unchanged" true
  checkpoint_label_tick "$T" "$EPOCHSECONDS" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { echo "a Forgejo card was not filed when labelling ran out of time"; rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '.[0]')"
  assert_eq "$(jq -r '.prs[0].url' <<<"$d")" "$link" || { echo "$d"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE ASKS' EXPLANATION WINDOW IS SHARED OUT BY PRODUCT: the first product has five asks, each a model call of two
# seconds, and the workspace's window is nine seconds. Alone, the first product would spend the whole window; the
# second product's ask still gets its explanation, and its card is filed, in the same run.
# THE SECOND PRODUCT GETS ITS SHARE THOUGH THE FIRST HAS FIVE CARDS. The explanation window (9 s) is split between the two
# products, four seconds each, and the explainer takes 2 s a card. The first product's five explanations (10 s) could fill
# the whole window alone, so without the share the second product gets nothing - which is what this asserts against. The
# window is 9 s, not 6: at 6 s each share was 3 s, so one 2 s explanation left a loaded runner 1 s for its own overhead and
# the second product's card was filed or not by scheduling luck. At 4 s a share, a product has about 2 s of slack, and the
# second product's own explanation is well inside what the first leaves it.
test_risk_asks_give_each_product_its_share_of_the_workspace_window() {
  _nd_ws
  local n
  for n in 71 72 73 74 75; do _fi_call "$T/.cel/checkpoint/bundle.jsonl" "$n" "Bundle change $n" "Changes a thing." "$(_fi_money)"; done
  _fi_call "$T/.cel/checkpoint/lone.jsonl" 81 "Gadget change" "Adds a gadget." "$(_fi_money)"
  _fi_slow_explainer 2
  CEL_CHECKPOINT_EXPLAIN_BUDGET=9 CEL_CHECKPOINT_EXPLAIN_FLOOR=1 checkpoint_label_tick "$T" "$((EPOCHSECONDS + 12))" >/dev/null 2>&1 || true
  assert_eq "$(jq -c 'select(.kind == "card")' "$T/.cel/checkpoint/lone.jsonl" | wc -l)" 1 \
    || { echo "the second product's card was not filed"; rm -rf "$T"; return 1; }
  # and the explanation the model wrote for it is recorded: a card is filed only once its explanation is, so a window
  # that ran out before the second product's explanation would leave no card at all
  assert_eq "$(jq -r 'select(.kind == "explanation") | .explanation' "$T/.cel/checkpoint/lone.jsonl")" \
    "The change adds a dark colour scheme to the settings page." \
    || { echo "the second product's explanation is missing: $(cat "$T/.cel/checkpoint/lone.jsonl")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LONG RECORD AND A LONG MAILBOX STILL GET A NEW CARD FILED AND AN ANSWER READ: just past what one argument to jq holds
# (128 KiB) when each is passed whole - 2300 earlier cards, all answered as an old record's are (about 62 bytes each in a map
# of carded calls), 1600 of their calls' outcomes (about 88 bytes each in the harvest's outcome map), 280 earlier PR titles
# (about 520 bytes each in the title map) and 6200 answered questions in the mailbox (about 22 bytes each). The new call's
# card is filed, the owner's answer to an earlier card is read, and the fill-in reads the product's open cards (their
# title map is the record's too) without a warning.
test_risk_a_long_record_and_mailbox_still_file_a_new_card() {
  _nd_ws
  local f box out id82
  f="$T/.cel/checkpoint/lone.jsonl"; box="$(cmd_inbox path --workspace bundled)"
  mkdir -p "$(dirname "$box")"
  jq -nc 'range(2300) | {kind: "card", id: "old-\(.)", day: "2026-11-01", at: "2026-11-01T00:00:00Z", workspace: "bundled",
    product: "lone", title: "Old card \(.)", why: "old", calls: [{id: "widget#\(100000 + .)@0123456789abcdef0123456789abcdef01234567"}]},
    {kind: "answer", card: "old-\(.)", at: "2026-11-02T00:00:00Z", by: "owner", via: "dashboard", answer: "Yes, all fine",
     dropped: null, labelled: 0, skipped: [], unclear: [], unknown: [], changed: [], note: null}' >> "$f"
  jq -nc 'range(280) | {kind: "title", v: 2, repo: "widget", pr: (100000 + .), title: "Old change \(.)",
    summary: ("An older change that did a thing to the widget. " * 8), url: "https://example.invalid/widget/pull/\(100000 + .)",
    media: [], at: "2026-11-01T00:00:00Z"}' >> "$f"
  jq -nc 'range(1600) | "widget#\(100000 + .)@0123456789abcdef0123456789abcdef01234567" as $id
    | {kind: "outcome", id: $id, repo: "widget", pr: (100000 + .), head: "0123456789abcdef0123456789abcdef01234567",
       at: "2026-11-01T00:00:00Z", outcome: "land", happened: "landed unchanged", final: true}' >> "$f"
  jq -nc 'range(6200) | {kind: "resolution", ref: "1790000000000\(100000 + .)", answer: "land", at: "2026-11-01T00:00:00Z"}' >> "$box"
  _fi_call "$f" 82 "Earlier change" "Changes a thing." "$(_fi_money)"
  id82="$(_nd_id 82)"
  jq -nc --arg id "$id82" '{kind: "card", id: "card-82", day: "2026-12-07", at: "2026-12-07T00:00:00Z", workspace: "bundled",
    product: "lone", title: "Earlier change", why: "money",
    calls: [{id: $id, repo: "widget", pr: 82, head: ($id | split("@")[1]), outcome: "land", happened: "landed unchanged"}]}' >> "$f"
  jq -nc '{kind: "resolution", ref: "card-82", answer: "Yes, all fine", by: "owner", via: "dashboard", at: "2026-12-08T00:00:00Z"}' >> "$box"
  _fi_call "$f" 81 "Gadget change" "Adds a gadget." "$(_fi_money)"
  out="$(checkpoint_label_tick "$T" 2>&1)" || true
  assert_eq "$(jq -c 'select(.kind == "card" and .calls[0].id == "'"$(_nd_id 81)"'")' "$f" | wc -l)" 1 \
    || { echo "the new call's card was not filed: $out"; rm -rf "$T"; return 1; }
  ! grep -q "lone's open risk cards" <<<"$out" || { echo "the fill-in could not read lone's open cards: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "answer" and .card == "card-82")' "$f" | wc -l)" 1 \
    || { echo "the owner's answer to card-82 was not read: $out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE FILL-IN READS EACH PRODUCT'S OPEN CARDS ONCE AND PASSES THEM ON: two products' open cards lack their explanations.
# In one run the fill-in reads each product's rows once (_checkpoint_blank_rows), and filling them in
# (_checkpoint_backfill) reads neither the rows nor the record again.
test_risk_fill_in_reads_each_products_open_cards_once_and_passes_them_on() {
  _nd_ws
  _fi_call "$T/.cel/checkpoint/bundle.jsonl" 71 "Bundle change" "Changes a thing." "$(_fi_money)"
  _fi_call "$T/.cel/checkpoint/lone.jsonl" 81 "Gadget change" "Adds a gadget." "$(_fi_money)"
  checkpoint_label_tick "$T" "$((EPOCHSECONDS + 60))" >/dev/null 2>&1 || true
  _fi_unexplain "$T/.cel/checkpoint/bundle.jsonl" "$T/.cel/checkpoint/lone.jsonl"
  _fi_slow_explainer 0; : > "$T/explain.log"; : > "$T/rows.log"
  eval "$(declare -f _checkpoint_blank_rows | sed '1s/^_checkpoint_blank_rows /_ck_real_blank_rows /')"
  eval "$(declare -f _checkpoint_all | sed '1s/^_checkpoint_all /_ck_real_all /')"
  _checkpoint_blank_rows() { printf '%s %s\n' "${FUNCNAME[1]}" "$2" >> "$T/rows.log"; _ck_real_blank_rows "$@"; }
  _checkpoint_all() { [ "${FUNCNAME[1]}" != _checkpoint_backfill ] || echo "record $1" >> "$T/rows.log"; _ck_real_all "$@"; }
  checkpoint_label_tick "$T" "$((EPOCHSECONDS + 60))" >/dev/null 2>&1 || true
  [ "$(_fi_requests | wc -l)" -ge 2 ] || { echo "the fill-in explained no card: $(_fi_requests | paste -sd, -)"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^checkpoint_label_all bundle$' "$T/rows.log")" 1 || { echo "bundle's rows: $(cat "$T/rows.log")"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^checkpoint_label_all lone$' "$T/rows.log")" 1 || { echo "lone's rows: $(cat "$T/rows.log")"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c -E '^(_checkpoint_backfill |record )' "$T/rows.log")" 0 || { echo "the fill-in read again: $(cat "$T/rows.log")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE FILL-IN'S TIME IS SHARED OUT BY PRODUCT, THE LONGEST WAITING FIRST: five open cards of the first product and one of
# the second lack their explanations, and the fill-in has sixteen seconds, four per model call. The first product gets its
# share (half) and the second product's card is still explained in the same run. The first request is the first
# product's, the one that has waited longest (no explanation at all). The calls are long beside the work around them
# (git, python, jq: a second or more on a loaded box), so the shares hold under load; with the first product given the
# whole window, it takes every call.
test_risk_fill_in_gives_each_product_its_share_and_the_longest_waiting_first() {
  _nd_ws
  local n
  for n in 71 72 73 74 75; do _fi_call "$T/.cel/checkpoint/bundle.jsonl" "$n" "Bundle change $n" "Changes a thing." "$(_fi_money)"; done
  _fi_call "$T/.cel/checkpoint/lone.jsonl" 81 "Gadget change" "Adds a gadget." "$(_fi_money)"
  _CK_EXPLAIN_PER_RUN=9 checkpoint_label_tick "$T" "$((EPOCHSECONDS + 60))" >/dev/null 2>&1 || true
  _fi_unexplain "$T/.cel/checkpoint/bundle.jsonl" "$T/.cel/checkpoint/lone.jsonl"
  _fi_slow_explainer 4
  : > "$T/explain.log"
  CEL_CHECKPOINT_EXPLAIN_BUDGET=16 CEL_CHECKPOINT_EXPLAIN_FLOOR=1 checkpoint_label_tick "$T" "$((EPOCHSECONDS + 9))" >/dev/null 2>&1 || true
  jq -e 'select(.kind == "explanation" and .pr == 81)' "$T/.cel/checkpoint/lone.jsonl" >/dev/null \
    || { echo "the second product's card was not explained; requests: $(_fi_requests | paste -sd, -)"; rm -rf "$T"; return 1; }
  assert_eq "$(_fi_requests | head -n 1)" 71 || { echo "the first request was not the longest waiting product's"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE EXPLANATION COUNT IS FOR THE WHOLE RUN, NOT FOR A PRODUCT OR A WORKSPACE: two products of the first workspace (three
# and two open cards, unexplained; the second has waited since 1 December) and a product of a second workspace (two) all
# have cards to explain, with plenty of time. Exactly five requests are made, and the product that has waited longest
# is asked first.
test_risk_explanation_run_bound_holds_across_products_and_workspaces() {
  _nd_ws
  local T1="$T" T2 n
  T2="$(_fi_second_ws)"
  for n in 101 102 103; do _fi_call "$T1/.cel/checkpoint/bundle.jsonl" "$n" "Bundle change $n" "Changes a thing." "$(_fi_money)"; done
  for n in 111 112; do _fi_call "$T1/.cel/checkpoint/lone.jsonl" "$n" "Gadget change $n" "Adds a gadget." "$(_fi_money)"; done
  for n in 121 122; do _fi_call "$T2/.cel/checkpoint/bundle.jsonl" "$n" "Second change $n" "Changes a thing." "$(_fi_money)"; done
  _CK_EXPLAIN_PER_RUN=99 checkpoint_label_all "$((EPOCHSECONDS + 60))" "$T1" "$T2" >/dev/null 2>&1 || true
  _fi_unexplain "$T1/.cel/checkpoint/bundle.jsonl" "$T1/.cel/checkpoint/lone.jsonl" "$T2/.cel/checkpoint/bundle.jsonl"
  _fi_seed_explanation "$T1/.cel/checkpoint/lone.jsonl" 190 2026-12-01T00:00:00Z
  _fi_seed_explanation "$T2/.cel/checkpoint/bundle.jsonl" 191 2026-12-07T00:00:00Z
  : > "$T1/explain.log"
  checkpoint_label_all "$((EPOCHSECONDS + 60))" "$T1" "$T2" >/dev/null 2>&1 || true
  assert_eq "$(_fi_requests | paste -sd, -)" "101,102,103,111,112" \
    || { echo "the run's explanation requests were not five, longest waiting first"; rm -rf "$T1" "$T2"; return 1; }
  rm -rf "$T1" "$T2"
}

# A CARD READ THAT FAILS IS NAMED IN THE LOG, AND TOLD TO THE OWNER ONCE IF IT REPEATS: the product's record cannot be read,
# so its open card cannot be read on any run. Each run names it; the owner hears it once, on the second run, and hears it
# cleared once the read works again.
test_risk_fill_in_names_a_failed_card_read_and_tells_the_owner_once_it_repeats() {
  _nd_ws
  local f box out
  f="$T/.cel/checkpoint/bundle.jsonl"; box="$(cmd_inbox path --workspace bundled)"
  _fi_call "$f" 201 "Dark scheme" "Adds a scheme." "$(_fi_money)"
  checkpoint_label_tick "$T" >/dev/null 2>&1 || true
  jq -e 'select(.kind == "card")' "$f" >/dev/null || { echo "no card was filed"; rm -rf "$T"; return 1; }
  chmod 000 "$f"
  if [ -r "$f" ]; then chmod 600 "$f"; echo "the record is still readable"; rm -rf "$T"; return 1; fi
  out="$(checkpoint_label_tick "$T" 2>&1)" || true
  assert_contains "$out" "could not read bundle's open risk cards" || { echo "run 1 said nothing: $out"; chmod 600 "$f"; rm -rf "$T"; return 1; }
  assert_contains "$out" "could not work out again bundle's open risk cards" || { echo "the labelling said nothing: $out"; chmod 600 "$f"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'checkpoint-read-bundle' "$box" || true)" 0 || { echo "the owner heard it before it repeated"; chmod 600 "$f"; rm -rf "$T"; return 1; }
  out="$(checkpoint_label_tick "$T" 2>&1)" || true
  assert_contains "$out" "could not read bundle's open risk cards" || { echo "run 2 said nothing: $out"; chmod 600 "$f"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'checkpoint-read-bundle' "$box" || true)" 1 || { echo "the owner was not told once"; chmod 600 "$f"; rm -rf "$T"; return 1; }
  out="$(checkpoint_label_tick "$T" 2>&1)" || true
  assert_contains "$out" "could not read bundle's open risk cards" || { echo "run 3 said nothing"; chmod 600 "$f"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'checkpoint-read-bundle' "$box" || true)" 1 || { echo "the owner was told again"; chmod 600 "$f"; rm -rf "$T"; return 1; }
  chmod 600 "$f"
  checkpoint_label_tick "$T" >/dev/null 2>&1 || true
  assert_contains "$(cat "$box")" "cleared:" || { echo "the owner was not told it cleared"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A DECISION READ THAT FAILS IS NAMED IN THE LOG: the workspace's mailbox cannot be read, so its open cards cannot be read.
test_risk_fill_in_names_a_failed_decision_read() {
  _nd_ws
  local box out
  box="$(cmd_inbox path --workspace bundled)"
  _fi_call "$T/.cel/checkpoint/bundle.jsonl" 202 "Dark scheme" "Adds a scheme." "$(_fi_money)"
  checkpoint_label_tick "$T" >/dev/null 2>&1 || true
  [ -f "$box" ] || { echo "no mailbox was written"; rm -rf "$T"; return 1; }
  chmod 000 "$box"
  if [ -r "$box" ]; then chmod 600 "$box"; echo "the mailbox is still readable"; rm -rf "$T"; return 1; fi
  out="$(checkpoint_label_tick "$T" 2>&1)" || true
  chmod 600 "$box"
  assert_contains "$out" "could not read the open decisions of bundled" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A STEP THAT CANNOT READ WHAT IS OPEN FAILS, AND DOES NOTHING: read as "nothing open", the asks would file each open card
# again, and the fill-in and the withdrawal would report a run that saw no card. The read can fail after the run's own check
# of the mailbox passed.
test_risk_steps_fail_and_do_nothing_when_the_open_cards_cannot_be_read() {
  _nd_ws
  local f="$T/.cel/checkpoint/bundle.jsonl" box before
  box="$(cmd_inbox path --workspace bundled)"
  _fi_call "$f" 201 "Dark scheme" "Adds a scheme." "$(_fi_money)"
  checkpoint_label_tick "$T" >/dev/null 2>&1 || true
  jq -e 'select(.kind == "decision")' "$box" >/dev/null || { echo "no card was filed"; rm -rf "$T"; return 1; }
  before="$(cat "$box" "$f")"
  (
    eval "$(declare -f cmd_inbox | sed '1s/^cmd_inbox /_real_cmd_inbox /')"
    cmd_inbox() { case "$*" in "export "*decision*) echo "refused: $*"; return 1 ;; esac; _real_cmd_inbox "$@"; }
    for s in "_checkpoint_questions $T bundle $f" "_checkpoint_withdraw_legacy $T" "_checkpoint_backfill $T bundle $f plain []"; do
      rc=0; out="$($s 2>&1)" || rc=$?
      [ "$rc" -ne 0 ] || { echo "${s%% *} took a refused read for no open cards: $out"; exit 1; }
      assert_contains "$out" "refused: export" || exit 1
    done
  ) || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$box" "$f")" "$before" || { echo "a step wrote something"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ONE UNREADABLE DECISION MAILBOX IS ONE OWNER ITEM FOR ITS WORKSPACE, NOT ONE PER PRODUCT: the cause is the mailbox's, so
# the workspace's key carries it; a product whose own record reads fine raises nothing. The owner hears it once, on the second run.
test_risk_fill_in_raises_one_mailbox_failure_per_workspace_not_per_product() {
  _nd_ws
  local box cards
  box="$(cmd_inbox path --workspace bundled)"
  _fi_call "$T/.cel/checkpoint/bundle.jsonl" 201 "Dark scheme" "Adds a scheme." "$(_fi_money)"
  _fi_call "$T/.cel/checkpoint/lone.jsonl" 211 "Gadget" "Adds a gadget." "$(_fi_money)"
  checkpoint_label_tick "$T" >/dev/null 2>&1 || true
  cards="$(jq -c 'select(.kind == "decision")' "$box" | wc -l)"
  chmod 200 "$box"
  if [ -r "$box" ]; then chmod 600 "$box"; echo "the mailbox is still readable"; rm -rf "$T"; return 1; fi
  checkpoint_label_tick "$T" >/dev/null 2>&1 || true
  checkpoint_label_tick "$T" >/dev/null 2>&1 || true
  chmod 600 "$box"
  # A workspace whose mailbox cannot be read sits the run out: no asks, so no card filed again for a call it cannot see.
  assert_eq "$(jq -c 'select(.kind == "decision")' "$box" | wc -l)" "$cards" || { echo "cards were filed while the mailbox could not be read"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'checkpoint-read-mailbox' "$box" || true)" 1 || { echo "the owner was not told once about the mailbox"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'checkpoint-read-bundle\|checkpoint-read-lone' "$box" || true)" 0 \
    || { echo "a product raised its own item for the mailbox's failure"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LONG EXPLANATION KEEPS WHOLE SENTENCES: an answer of about 1,200 characters is cut at a sentence end, within
# 900 characters, ending with a full stop and no ellipsis - never a part sentence.
test_risk_explanation_keeps_whole_sentences_under_900_characters() {
  local text i ex row out
  row='{"repo":"widget","pr":7,"head":"abc","title":"t","summary":"s","floors":[]}'
  text=""
  for i in $(seq 1 20); do text+="Sentence $i of the widget change reads plainly and stops here. "; done
  text="${text% }"
  assert_eq "$(( ${#text} > 1100 ))" 1 || return 1
  out="$(_ex_parse "$(jq -nc --arg e "$text" '{explanation: $e, touches: []}')" "$row")" \
    || { echo "the explanation was refused"; return 1; }
  ex="$(jq -r .explanation <<<"$out")"
  [ "${#ex}" -le 900 ] || { echo "kept ${#ex} characters"; return 1; }
  [ "${#ex}" -ge 837 ] || { echo "kept only ${#ex} characters: the whole sentences that fit are not all kept"; return 1; }
  case "$ex" in *...*) echo "the explanation was cut with an ellipsis"; return 1 ;; esac
  case "$ex" in *.) ;; *) echo "the explanation does not end with a full stop"; return 1 ;; esac
  case "$text" in "$ex "*) ;; *) echo "the explanation is not whole sentences of the answer"; return 1 ;; esac
}

# THE EXPLANATION IS ABOUT THE CHANGE: a leading "Your PR" or "your change" reads "This PR" or "this change".
test_risk_explanation_says_this_pr_not_your_pr() {
  local row out
  row='{"repo":"widget","pr":7,"head":"abc","title":"t","summary":"s","floors":[]}'
  out="$(_ex_parse '{"explanation": "Your PR renames the widget setting. It is kept as it was.", "touches": []}' "$row")" \
    || { echo "the explanation was refused"; return 1; }
  assert_eq "$(jq -r .explanation <<<"$out")" "This PR renames the widget setting. It is kept as it was." || return 1
  out="$(_ex_parse '{"explanation": "your change renames the widget setting.", "touches": []}' "$row")" \
    || { echo "the explanation was refused"; return 1; }
  assert_eq "$(jq -r .explanation <<<"$out")" "this change renames the widget setting."
}

# A SENTENCE ABOUT THE READING IS NOT THE CHANGE: one that begins "The diff", "From the diff", "I" or "Note:" is
# dropped; "diff" inside a sentence about the change is kept.
test_risk_explanation_drops_notes_on_the_reading_and_keeps_diff_in_a_sentence() {
  local row out
  row='{"repo":"widget","pr":7,"head":"abc","title":"t","summary":"s","floors":[]}'
  out="$(_ex_parse '{"explanation": "The change moves the diff viewer to the right. It changes how each diff is shown. The diff is whole, so nothing is cut short. From the diff, nothing else changed. I read the whole file. Note: the setting keeps its name.", "touches": []}' "$row")" \
    || { echo "the explanation was refused"; return 1; }
  assert_eq "$(jq -r .explanation <<<"$out")" "The change moves the diff viewer to the right. It changes how each diff is shown."
}

# A CARD WHOSE EXPLANATION HAS USED ITS THREE TRIES SAYS SO: what it changed could not be explained from its diff, and
# nothing claims a later run. The model is asked three times, each at least six hours after the last, and never after.
test_risk_card_whose_explanation_tries_are_used_up_says_it_could_not_be_explained() {
  _nd_ws
  local floors h at
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 88 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 88 land "landed unchanged" true
  _bk_gh_list '[{"number":88,"title":"Refund path","state":"OPEN","body":"Refunds."}]'
  _nd_seed_explanations
  CEL_CHECKPOINT_EXPLAIN_BUDGET=0 checkpoint_label_tick "$T" "$((EPOCHSECONDS - 1))" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'widget#88 ')" 1 || { echo "the card was not filed"; rm -rf "$T"; return 1; }
  # As a card an earlier release filed: its call has no explanation in the record.
  jq -c 'select(.kind != "explanation")' "$T/.cel/checkpoint/bundle.jsonl" > "$T/b.tmp" && mv "$T/b.tmp" "$T/.cel/checkpoint/bundle.jsonl"
  _nd_explainer
  _nd_explain_answer 'the model wrote no JSON at all'
  for at in 2026-12-08T16:00:00Z 2026-12-08T23:00:00Z 2026-12-09T06:00:00Z 2026-12-09T13:00:00Z; do
    _nd_clock "$at"
    checkpoint_label_tick "$T" "$((EPOCHSECONDS + 30))" >/dev/null 2>&1
  done
  assert_eq "$(grep -c '^--request--$' "$T/explain.log")" 3 || { echo "the model was not asked three times and no more"; rm -rf "$T"; return 1; }
  h="$(_bk_card 'widget#88 ' | jq -r .happened)"
  assert_contains "$h" "What it changed could not be explained from its diff." || { echo "$h"; rm -rf "$T"; return 1; }
  case "$h" in *"later run"*) echo "the card claims a later run: $h"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}

# ------------------------------------ the touches cap and the PR's own images (review round 3)
# A PR's image or video files, added at its head, are its screenshots: a UI PR whose description links none still shows them.
test_risk_ui_pr_adding_an_image_shows_it_at_its_head_when_its_description_links_none() {
  _nd_ws
  local floors head d
  _nd_add_file 91 docs/evidence/settings.png "image bytes"
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 91 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme." 2
  _nd_outcome 91 land "landed unchanged" true
  head="$(_nd_head 91)"
  _bk_gh_list '[{"number":91,"title":"Settings page gets a dark scheme","state":"OPEN","body":"Adds a dark colour scheme."}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '.[0]')"
  assert_contains "$(jq -r .happened <<<"$d")" "Screenshots and video in the PR:" || { echo "$d"; rm -rf "$T"; return 1; }
  assert_contains "$(jq -r .happened <<<"$d")" "/widget/blob/$head/docs/evidence/settings.png" || { echo "$d"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE LINKS OF A PR'S ADDED IMAGES AND VIDEO ARE AT ITS HEAD, ON THE FORGE'S OWN FILE PAGE, AS LINKS: GitHub's blob, or the
# forge's file at the commit, with the PR's own scheme (the box's Forgejo is http). Not inline: a private repo's file needs
# the owner's forge login, which an image on the dashboard cannot send.
test_risk_added_images_and_video_are_linked_at_the_head_on_github_and_forgejo() {
  local gh fj fs
  gh="$(jq -nc '{paths: ["docs/evidence/shot.png", "src/app.ts", "docs/clip.mp4"], pr_url: "https://github.com/someone/widget/pull/91", head: "abc123"}' | python3 "$CEL_ROOT/tools/checkpoint/explain.py" added)" || { echo "explain.py added refused"; return 1; }
  assert_eq "$(jq -c '[.[] | {url, inline}]' <<<"$gh")" '[{"url":"https://github.com/someone/widget/blob/abc123/docs/evidence/shot.png","inline":false},{"url":"https://github.com/someone/widget/blob/abc123/docs/clip.mp4","inline":false}]' || { echo "$gh"; return 1; }
  fj="$(jq -nc '{paths: ["docs/evidence/shot.png"], pr_url: "http://forgejo.internal/someone/widget/pulls/91", head: "abc123"}' | python3 "$CEL_ROOT/tools/checkpoint/explain.py" added)" || { echo "explain.py added refused"; return 1; }
  assert_eq "$(jq -c '[.[] | {url, kind, inline}]' <<<"$fj")" '[{"url":"http://forgejo.internal/someone/widget/src/commit/abc123/docs/evidence/shot.png","kind":"image","inline":false}]' || { echo "$fj"; return 1; }
  fs="$(jq -nc '{paths: ["a.png"], pr_url: "ftp://forgejo.internal/someone/widget/pulls/91", head: "abc123"}' | python3 "$CEL_ROOT/tools/checkpoint/explain.py" added)" || { echo "explain.py added refused"; return 1; }
  assert_eq "$fs" '[]' || { echo "a scheme that is not http(s) gave links: $fs"; return 1; }
}

# A PR that changes no UI shows no screenshots line, even when it adds an image.
test_risk_a_pr_that_changes_no_ui_adds_no_screenshots_line() {
  _nd_ws
  local floors h
  _nd_add_file 92 docs/evidence/notes.png "image bytes"
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 92 2026-12-06T10:00:00Z block "$floors" "[]" "Refund note" "Adds a note."
  _nd_outcome 92 land "landed unchanged" true
  _bk_gh_list '[{"number":92,"title":"Refund note","state":"OPEN","body":"Adds a note.","url":"https://github.com/someone/widget/pull/92"}]'
  _nd_seed_explanations
  CEL_CHECKPOINT_EXPLAIN_BUDGET=0 checkpoint_label_tick "$T" "$((EPOCHSECONDS - 1))" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'widget#92 ')" 1 || { echo "the card was not filed"; rm -rf "$T"; return 1; }
  h="$(_bk_card 'widget#92 ' | jq -r .happened)"
  case "$h" in *"Screenshots and video"*|*"no screenshots or video"*) echo "a screenshots line on a card that changes no UI: $h"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}

# A MODEL TOUCH THAT IS ONLY A PATH IS DROPPED: it says nothing of what changed. A file, a file with its line, and two files
# are dropped; a touch with words beside the same file is kept.
test_risk_model_touch_that_is_only_a_path_is_dropped() {
  local row ans out
  row='{"repo":"widget","pr":7,"head":"abc","title":"t","summary":"s","floors":[]}'
  ans='{"explanation": "The change adds a timeout.", "touches": [{"kind": "settings", "what": "src/config/settings.ts"}, {"kind": "settings", "what": "src/config/limits.ts line 4"}, {"kind": "data", "what": "src/store/export.ts and src/store/import.ts"}, {"kind": "settings", "what": "src/config/settings.ts sets the timeout"}]}'
  out="$(_ex_parse "$ans" "$row")" || { echo "the explanation was refused"; return 1; }
  assert_eq "$(jq -c '[.touches[] | "\(.kind): \(.what)"]' <<<"$out")" '["settings: src/config/settings.ts sets the timeout"]' || { echo "$out"; return 1; }
}

# A SETTING KEY IS NOT A PATH: "app.json expo.name" names a setting, and is kept; a word is a path only with a folder or
# a known file extension.
test_risk_model_touch_naming_a_setting_key_is_kept() {
  local row ans out
  row='{"repo":"widget","pr":7,"head":"abc","title":"t","summary":"s","floors":[]}'
  ans='{"explanation": "The change renames the app.", "touches": [{"kind": "settings", "what": "app.json expo.name"}, {"kind": "settings", "what": "workspace.yaml review.model"}, {"kind": "settings", "what": "app.json"}]}'
  out="$(_ex_parse "$ans" "$row")" || { echo "the explanation was refused"; return 1; }
  assert_eq "$(jq -c '[.touches[] | "\(.kind): \(.what)"]' <<<"$out")" '["settings: app.json expo.name","settings: workspace.yaml review.model"]' || { echo "$out"; return 1; }
}

# A SIGNAL THE DIFF SHOWS ONLY IN A TEST OR FIXTURE IS NOT A TOUCH (it still shows where it tripped), and its signal is
# not said to have no place.
test_risk_a_signal_located_only_in_a_fixture_is_not_a_touch() {
  local row out
  row='{"repo":"widget","pr":7,"head":"abc","title":"t","summary":"s","floors":[],"t2_cases":["money-per-call"],"locations":{"state":"read","cases":{"money-per-call":[{"file":"src/auth/authz-fixture.ts","line":4,"match":"openrouter","what":"x"},{"file":"tests/guide.test.ts","line":9,"match":"OpenRouter","what":"x"}]},"ui_paths":[],"truncated":false}}'
  out="$(_ex_parse '{"explanation": "The change adds roles.", "touches": []}' "$row")" || { echo "the explanation was refused"; return 1; }
  assert_eq "$(jq -c '[.touches, .unplaced]' <<<"$out")" '[[],false]' || { echo "$out"; return 1; }
}

# A PATH SEVERAL SIGNALS TRIP ON IS ONE TOUCH, OF ITS STRONGEST KIND (money over data), with every signal on its one line.
test_risk_a_path_several_signals_trip_on_is_one_touch_of_its_strongest_kind() {
  local row out
  row='{"repo":"widget","pr":7,"head":"abc","title":"t","summary":"s","floors":[{"case":"data-bulk","floor":"ask","evidence":[{"file":"server/src/ledger.ts","line":9,"match":"bulk","what":"x"}]},{"case":"money-invoices","floor":"ask","evidence":[{"file":"server/src/ledger.ts","line":3,"match":"ledger","what":"x"}]}]}'
  out="$(_ex_parse '{"explanation": "The change rewrites the ledger.", "touches": []}' "$row")" || { echo "the explanation was refused"; return 1; }
  assert_eq "$(jq -c '[.touches[] | "\(.kind): \(.what)"]' <<<"$out")" '["money: server/src/ledger.ts (bulk data changes; invoices and receipts)"]' || { echo "$out"; return 1; }
}

# The call names the PR's branch (the forge's head ref), so the dashboard finds the PR's .shots folder of a merged PR too.
test_checkpoint_record_names_the_pr_branch_not_a_pull_ref() {
  _ck_git_ws "tests/app.test.ts=it(\"app\", () => {});"
  ( cd "$T" && export STUB_BRANCH=refs/pull/7/head && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .branch)" null || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_checkpoint_record_names_the_pr_branch() {
  _ck_git_ws "tests/app.test.ts=it(\"app\", () => {});"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .branch)" feature || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
