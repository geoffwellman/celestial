# shellcheck shell=bash
# The monthly clear-out card (cel skills audit --ask|--apply|--tick, lib/skills.sh): the card is
# filed once a month, nothing moves until the owner answers, and an answer is done once.
# Run in-process with the mailbox as a file (the Rust `cel inbox` is replaced by a three-verb
# stand-in: path, append, whoami), so this suite needs no built runtime; what cel decide itself
# does with an answer is tests/decide.test.sh's. Nothing from the live box is read or written.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/skills.sh"

assert_not_contains() {
  case "$1" in *"$2"*) printf 'assert_not_contains failed\n  haystack: [%s]\n  needle:   [%s]\n' "$1" "$2" >&2; return 1 ;; esac
  return 0
}
_sk_put() { # <folder> <name> <description>
  mkdir -p "$1"
  printf -- '---\nname: %s\ndescription: %s\n---\nbody\n' "$2" "$3" > "$1/SKILL.md"
}
cmd_inbox() { # the mailbox is $T/inbox/<ws>.jsonl
  local sub="$1" ws="" dir=0; shift
  while [ $# -gt 0 ]; do case "$1" in --workspace) ws="$2"; shift ;; --dir) dir=1 ;; --json) ;; esac; shift; done
  case "$sub" in
    path) if [ "$dir" = 1 ]; then printf '%s' "$T/inbox"; elif [ -n "$ws" ]; then printf '%s/inbox/%s.jsonl' "$T" "$ws"; else printf '{"workspace":"alpha","known":true}'; fi ;;
    append) cat >> "$T/inbox/$ws.jsonl" ;;
    export) if [ -f "$T/inbox/$ws.jsonl" ]; then cat "$T/inbox/$ws.jsonl"; fi ;;
    whoami) printf 'tester' ;;
    *) return 0 ;;
  esac
}
_card_fixture() {
  T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_MANIFEST="$CEL_ROOT/agents.yaml" CEL_MANIFEST_CACHE="$T/cache"
  export CEL_DECIDE_TTY=1 CEL_INBOX_DIR="$T/inbox" XDG_DATA_HOME="$T/xdg"
  mkdir -p "$HOME" "$T/alpha" "$T/inbox"
  printf 'name: alpha\nproducts:\n  - name: widget\n    repos: []\n' > "$T/alpha/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  _sk_put "$HOME/.omp/agent/managed-skills/gadget-notes" gadget-notes "Notes on a gadget."
  _sk_put "$T/alpha/skills/widget-tips" widget-tips "Tips for a widget."
  _sk_put "$T/alpha/skills/old-recipe" old-recipe "A recipe nobody uses."
  touch -d 2026-01-01 "$HOME/.omp/agent/managed-skills/gadget-notes/SKILL.md" "$T/alpha/skills/widget-tips/SKILL.md" "$T/alpha/skills/old-recipe/SKILL.md"
  export CEL_SKILLS_LOG_ROOTS="$T/logs" CEL_SKILLS_NOW="$(date -u -d 2027-03-01 +%s)"
  mkdir -p "$T/logs"
  # widget-tips was read 19 days before the (fixed) now of the tests
  printf '%s\n' '{"type":"message","timestamp":"2027-02-10T09:00:00.000Z","message":{"content":[{"type":"toolCall","name":"read","arguments":{"path":"/x/widget-tips/SKILL.md"}}]}}' > "$T/logs/a.jsonl"
  cmd_skills reads --scan >/dev/null
}
_audit() { cmd_skills audit "$@" 2>&1; }
_card() { jq -r '.card' <<< "$(_audit --json)"; }
_answer() { # <id> <label>: what cel decide answer records on the card
  printf '%s\n' "$(jq -nc --arg id "$1" --arg a "$2" '{id: "r1", ts: "2027-03-02T00:00:00+00:00", kind: "resolution", ref: $id, by: "owner", to: "owner", answer: $a}')" | cmd_inbox append --workspace alpha
}
_open_cards() { _DECIDE_DEFERRED=with decide_open_json alpha | jq -s '[.[] | select(.title == "Learned skills not read in 60 days")]'; }

test_the_card_is_filed_once_a_month_names_the_count_and_examples_and_moves_nothing() {
  _card_fixture
  local out cards
  out="$(_audit --tick --ws alpha --json)" || { echo "tick failed: $out"; return 1; }
  cards="$(_open_cards)"
  assert_eq "$(jq length <<< "$cards")" "1" || { echo "$out"; return 1; }
  assert_eq "$(jq -r '.[0].options | map(.label) | join("|")' <<< "$cards")" "Move them to trash|Keep them" || return 1
  assert_contains "$(jq -r '.[0].context' <<< "$cards")" "2 of the 3 learned skills" || return 1
  assert_contains "$(jq -r '.[0].context' <<< "$cards")" "old-recipe" || return 1
  assert_contains "$(jq -r '.[0].context' <<< "$cards")" "tokens" || return 1
  # a second tick in the month: no second card; nothing moved; an apply before an answer moves nothing
  _audit --tick --ws alpha --json >/dev/null
  assert_eq "$(_open_cards | jq length)" "1" || return 1
  _audit --apply --json >/dev/null
  [ -f "$T/alpha/skills/old-recipe/SKILL.md" ] && [ -f "$HOME/.omp/agent/managed-skills/gadget-notes/SKILL.md" ] || { echo "a skill moved before an answer"; return 1; }
  assert_eq "$(jq -r .state <<< "$(_card)")" "open" || return 1
}

test_a_month_with_nothing_unread_files_no_card() {
  _card_fixture
  touch -d 2027-02-01 "$HOME/.omp/agent/managed-skills/gadget-notes/SKILL.md" "$T/alpha/skills/widget-tips/SKILL.md" "$T/alpha/skills/old-recipe/SKILL.md"
  _audit --tick --ws alpha --json >/dev/null
  assert_eq "$(_open_cards | jq length)" "0" || return 1
}

test_the_move_answer_moves_each_skill_on_the_card_to_trash_once_and_a_late_read_keeps_one() {
  _card_fixture
  _audit --ask --ws alpha >/dev/null
  local id a; id="$(jq -r .id <<< "$(_card)")"
  _answer "$id" "Move them to trash"
  # gadget-notes is read after the card was filed: it stays
  printf '%s\n' '{"type":"message","timestamp":"2099-01-01T09:00:00.000Z","message":{"content":[{"type":"toolCall","name":"read","arguments":{"path":"/x/gadget-notes/SKILL.md"}}]}}' >> "$T/logs/a.jsonl"
  cmd_skills reads --scan >/dev/null
  a="$(_audit --apply --json)"
  assert_contains "$(jq -r '.notes | join(" ")' <<< "$a")" "moved 1 skill to trash" || { echo "$a"; return 1; }
  [ ! -e "$T/alpha/skills/old-recipe" ] || { echo "old-recipe is still in place"; return 1; }
  [ -f "$HOME/.omp/agent/managed-skills/gadget-notes/SKILL.md" ] || { echo "a skill read since the card moved"; return 1; }
  [ -f "$T/alpha/skills/widget-tips/SKILL.md" ] || { echo "widget-tips (read on 12-10) was never on the card"; return 1; }
  assert_eq "$(jq -r '.trash | map(.name) | join(",")' <<< "$a")" "old-recipe" || return 1
  assert_eq "$(jq -r .card.state <<< "$a")" "moved" || return 1
  assert_not_contains "$(jq -r '.notes | join(" ")' <<< "$(_audit --apply --json)")" "moved" || return 1
}

test_card_partial_move_and_retry() {
  _card_fixture
  _audit --ask --ws alpha --json >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "$_SKILLS_CARD_MOVE"
  mv() {
    case "$3" in */trash/*) [ ! -e "$T/first" ] || return 1; touch "$T/first" ;; esac
    command mv "$@"
  }
  local a; a="$(_audit --apply --json)"
  unset -f mv
  assert_contains "$a" 'moved 1' && assert_contains "$a" '1 not moved' && assert_contains "$a" 'could not move it' || return 1
  local tick; tick="$(CEL_ROLE=solo _audit --tick --ws alpha --json)"
  assert_eq "$(jq -r .card.reason <<< "$tick")" "$(jq -r .card.reason <<< "$a")" || return 1
  assert_eq "$(jq .card.moved <<< "$(_audit --apply --json)")" 2
}

test_interrupted_move_refreshes_the_workspace_of_the_first_skill() {
  _card_fixture
  _skills_refresh() { printf '%s\n' "$@" > "$T/refreshed"; }
  local rc=0
  CEL_SKILLS_STOP_AT=moved cmd_skills rm old-recipe widget-tips >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 99 || return 1
  [ ! -e "$T/alpha/skills/old-recipe" ] && [ -d "$T/alpha/skills/widget-tips" ] || return 1
  assert_eq "$(<"$T/refreshed")" alpha
}

test_keep_large_card() {
  _card_fixture
  _audit --ask --ws alpha --json >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "$_SKILLS_CARD_KEEP"
  _skills_state_put '.card.names = [range(5000) | "long-learned-skill-name-number-\(.)"]'
  _audit --apply --json >/dev/null
  assert_eq "$(jq '.kept | length' "$(_skills_state_file)")" 5000
}

test_tick_and_answer_share_the_write_lock() {
  _card_fixture
  _audit --ask --ws alpha --json >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "$_SKILLS_CARD_KEEP"
  (
    flock 9
    _audit --tick --ws alpha --json >"$T/tick" 9>&- & local t=$!
    _audit --apply --json >"$T/apply" 9>&- & local a=$!
    sleep 1
    local before; before="$(jq -r '.card.applied // false' "$(_skills_state_file)")"
    flock -u 9
    wait "$t" "$a"
    assert_eq "$before" false && assert_eq "$(jq -r .card.state "$(_skills_state_file)")" kept
  ) 9>>"$(_skills_home)/.lock"
}

test_the_keep_answer_moves_nothing_and_does_not_ask_about_them_for_sixty_days() {
  _card_fixture
  _audit --ask --ws alpha >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "Keep them"
  local a; a="$(_audit --apply --json)"
  [ -f "$T/alpha/skills/old-recipe/SKILL.md" ] || { echo "keep moved a skill"; return 1; }
  assert_eq "$(jq -r .count <<< "$a")" "0" || { echo "a kept skill is still unread"; return 1; }
  assert_eq "$(jq -r .card.state <<< "$a")" "kept" || return 1
}

test_a_process_that_is_no_person_leaves_the_move_answer_for_the_owner() {
  _card_fixture
  _audit --ask --ws alpha >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "Move them to trash"
  local out; out="$(CEL_ROLE=solo _audit --apply --json)"
  [ -f "$T/alpha/skills/old-recipe/SKILL.md" ] || { echo "an agent's apply moved a skill"; return 1; }
  assert_contains "$out" "waiting for the dashboard or his shell" || return 1
  assert_contains "$(jq -r .reason <<< "$(_card)")" "waiting for the dashboard or his shell" || { echo "the answered card does not say why it has not moved"; return 1; }
  # and the owner's pass does it afterwards
  assert_contains "$(_audit --apply --json)" "moved" || return 1
  [ ! -e "$T/alpha/skills/old-recipe" ] || return 1
}

# An installed skill of the same name (its own agent's, in ~/.claude/skills) is not the learned one: the
# answer moves the learned skill and leaves the installed one. Before, the name was in two places and
# the whole clear-out refused, so every hourly pass refused it again.
test_a_same_name_skill_in_another_place_does_not_stall_the_answered_clear_out() {
  _card_fixture
  _sk_put "$HOME/.claude/skills/old-recipe" old-recipe "An installed recipe with the same name."
  _audit --ask --ws alpha >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "Move them to trash"
  local a; a="$(_audit --apply --json)"
  assert_contains "$(jq -r '.notes | join(" ")' <<< "$a")" "moved 2 skills to trash" || { echo "$a"; return 1; }
  [ ! -e "$T/alpha/skills/old-recipe" ] || { echo "the learned old-recipe did not move"; return 1; }
  [ -f "$HOME/.claude/skills/old-recipe/SKILL.md" ] || { echo "the installed old-recipe moved"; return 1; }
  assert_eq "$(jq -r .card.state <<< "$a")" "moved" || return 1
  assert_eq "$(jq -r .card.reason <<< "$a")" "null" || return 1
}

# The card names whole folders: a skill whose folder is a prefix of a carded one (old-rec beside
# old-recipe), unread but filed after the card, was never on it and stays.
test_a_skill_whose_folder_is_a_prefix_of_a_carded_one_is_not_moved() {
  _card_fixture
  _audit --ask --ws alpha >/dev/null
  _sk_put "$T/alpha/skills/old-rec" old-rec "Not on the card."
  touch -d 2026-01-01 "$T/alpha/skills/old-rec/SKILL.md"
  cmd_skills reads --scan >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "Move them to trash"
  local a; a="$(_audit --apply --json)"
  [ ! -e "$T/alpha/skills/old-recipe" ] || { echo "the carded old-recipe did not move"; return 1; }
  [ -f "$T/alpha/skills/old-rec/SKILL.md" ] || { echo "old-rec moved though it was never on the card"; return 1; }
  assert_eq "$(jq -r '.trash | map(.name) | sort | join(",")' <<< "$a")" "gadget-notes,old-recipe" || return 1
}

test_an_unanswered_card_files_no_second_one_next_month() {
  _card_fixture
  _audit --ask --ws alpha >/dev/null
  _skills_state_put '.card.month = "2020-01"'
  _audit --tick --ws alpha --json >/dev/null
  assert_eq "$(_open_cards | jq length)" "1" || return 1
}

# a4: a skill read after it went to trash is flagged on its trash row, and restore puts it back
test_a_read_after_the_move_flags_the_trash_row_and_restore_brings_it_back() {
  _card_fixture
  _audit --ask --ws alpha >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "Move them to trash"
  _audit --apply --json >/dev/null
  local a; a="$(_audit --json)"
  assert_eq "$(jq -r '.trash[] | select(.name == "old-recipe") | .read_since' <<< "$a")" "false" || return 1
  printf '%s\n' '{"type":"message","timestamp":"2099-01-01T09:00:00.000Z","message":{"content":[{"type":"toolCall","name":"read","arguments":{"path":"/x/old-recipe/SKILL.md"}}]}}' >> "$T/logs/a.jsonl"
  cmd_skills reads --scan >/dev/null
  a="$(_audit --json)"
  assert_eq "$(jq -r '.trash[] | select(.name == "old-recipe") | .read_since' <<< "$a")" "true" || return 1
  ( cmd_skills restore old-recipe ) >/dev/null 2>&1 || { echo "restore refused"; return 1; }
  [ -f "$T/alpha/skills/old-recipe/SKILL.md" ] || { echo "restore did not bring it back"; return 1; }
  assert_eq "$(jq -r '.trash | length' <<< "$(_audit --json)")" "1" || { echo "the trash should hold only the other skill"; return 1; }
}

# the real list is ~1,100 names: one catalog read, not one per name
test_a_clear_out_of_three_hundred_skills_is_one_pass() {
  _card_fixture
  local i; for i in $(seq 1 300); do _sk_put "$T/alpha/skills/bulk-$i" "bulk-$i" "Bulk $i."; touch -d 2026-01-01 "$T/alpha/skills/bulk-$i/SKILL.md"; done
  _audit --ask --ws alpha >/dev/null
  _answer "$(jq -r .id <<< "$(_card)")" "Move them to trash"
  local t0=$SECONDS a; a="$(_audit --apply --json)"
  assert_contains "$(jq -r '.notes | join(" ")' <<< "$a")" "moved 302 skills" || { echo "$a" | head -c 600; return 1; }
  [ $((SECONDS - t0)) -lt 90 ] || { echo "took $((SECONDS - t0)) s"; return 1; }
  [ ! -e "$T/alpha/skills/bulk-300" ] || return 1
}
