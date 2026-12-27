# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/decide.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/outside-suite.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)

# Two registered workspaces and a mailbox dir, nothing from the live box.
_decide_fixture() {
  T="$(mktemp -d)"
  export HOME="$T/home"; mkdir -p "$HOME"
  export CEL_REGISTRY="$T/registry.yaml"
  export CEL_INBOX_DIR="$T/inbox"; mkdir -p "$CEL_INBOX_DIR"; rt_mail_switch "$CEL_INBOX_DIR" || exit 1
  mkdir -p "$T/alpha" "$T/bundle"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  bundle: {path: "%s/bundle"}\n' "$T" "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$T/alpha/workspace.yaml"
  printf 'name: bundle\n' > "$T/bundle/workspace.yaml"
  # a person at a terminal: answer|drop from a shell need one on stdin
  # (CEL_DECIDE_TTY stands in for it under this suite alone)
  export CEL_DECIDE_TTY=1
}
# ask refuses a question with no real context; every fixture gives one
# (a later --context in "$@" wins).
DECIDE_CTX="The widget build broke after the alpha merge and the beta release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, beta slips."
_ask_as() { # <asker> <ws> args...
  local who="$1" ws="$2"; shift 2
  CEL_INBOX_ME="$who" cmd_decide ask --workspace "$ws" --context "$DECIDE_CTX" "$@" 2>/dev/null
}

test_ask_then_list_shows_it_once_with_the_recommendation() {
  _decide_fixture
  local id
  id="$(_ask_as alpha-orch alpha --title "pick a style" \
    --option "flat::quick, plain" --option "glossy::slower, prettier" \
    --recommend 2 --blocks "the landing page" --context "docs/style.md - $DECIDE_CTX")"
  [ -n "$id" ] || { echo "ask printed no id"; return 1; }
  local out; out="$(cmd_decide list 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$out" | grep -c 'pick a style' || true)" "1"
  assert_contains "$out" "alpha"
  assert_contains "$out" "alpha-orch"
  assert_contains "$out" "glossy"
  assert_contains "$out" "the landing page"
  assert_contains "$out" "docs/style.md"
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$j" | jq -r '.recommended')" "2"
  assert_eq "$(printf '%s\n' "$j" | jq -r '.workspace')" "alpha"
  assert_eq "$(printf '%s\n' "$j" | jq -r '.asker')" "alpha-orch"
  rm -rf "$T"
}
# A text that is only white space is no text: the ask, the to-do and the
# notice each refuse it, say nothing was sent, and write nothing.
test_a_blank_required_text_is_refused_and_nothing_is_sent() {
  _decide_fixture
  local b out rc c
  local real="The gateway account ran out of credit, and only the owner can top it up."
  export CEL_INBOX_ME=alpha-orch
  for b in "" "   " $'\n \t\n'; do
    for c in title option context todo happened notice; do
      rc=0
      case "$c" in
        title) out="$( (cmd_decide ask --workspace alpha --context "$DECIDE_CTX" --title "$b" --option "a::x") 2>&1)" || rc=$? ;;
        option) out="$( (cmd_decide ask --workspace alpha --context "$DECIDE_CTX" --title "pick" --option "$b::x") 2>&1)" || rc=$? ;;
        context) out="$( (cmd_decide ask --workspace alpha --context "$b" --title "pick" --option "a::x") 2>&1)" || rc=$? ;;
        todo) out="$( (cmd_decide todo --workspace alpha --title "$b" --happened "$real") 2>&1)" || rc=$? ;;
        happened) out="$( (cmd_decide todo --workspace alpha --title "Top up" --happened "$b") 2>&1)" || rc=$? ;;
        notice) out="$( (cmd_decide notice landed --workspace alpha --title "$b") 2>&1)" || rc=$? ;;
      esac
      [ "$rc" -ne 0 ] || { echo "$c: a blank text was accepted ('$b'): $out"; rm -rf "$T"; return 1; }
      case "$out" in *[Nn]"othing was sent"*) ;; *) echo "$c: does not say nothing was sent ('$b'): $out"; rm -rf "$T"; return 1 ;; esac
    done
  done
  [ -z "$(rt_mail_filed alpha)" ] || { echo "a refused text was written"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# An agent's own questions: --workspace and --asker narrow the list.
test_list_narrows_to_a_workspace_and_an_asker() {
  _decide_fixture
  _ask_as alpha-orch alpha --title "alpha's question" --option "a::x" >/dev/null
  _ask_as bundle-orch bundle --title "bundle's question" --option "b::y" >/dev/null
  _ask_as other-orch bundle --title "other's question" --option "c::z" >/dev/null
  local out
  out="$(cmd_decide list --workspace bundle --asker bundle-orch 2>/dev/null)"
  assert_contains "$out" "bundle's question"
  case "$out" in *"alpha's question"*|*"other's question"*) echo "filter let others through: $out"; rm -rf "$T"; return 1;; esac
  assert_eq "$(cmd_decide list --json --workspace bundle 2>/dev/null | wc -l | tr -d ' ')" 2
  assert_contains "$(cmd_decide list --asker nobody-orch 2>&1)" "no open owner decisions from nobody-orch"
  rm -rf "$T"
}

# A mailbox is mostly other mail, and one line of it that is not JSON (a torn
# write) once hid every question in that workspace: the list read the whole
# file as one document. Each line is read on its own now - a torn decision
# line included - and a status line that only mentions a decision's kind in
# its text is not a decision.
test_list_reads_past_other_mail_and_a_torn_line() {
  rt_mail_cannot_switch "writes a torn line into the mailbox file" && return 0
  _decide_fixture
  local id f; id="$(_ask_as alpha-orch alpha --title "pick a style" --option "a::x")"
  f="$CEL_INBOX_DIR/alpha.jsonl"
  printf '{"id":"1","kind":"status","to":"owner","message":"torn\n' >> "$f"
  printf '{"id":"3","kind":"decision","to":"owner","title":"cut sho\n' >> "$f"
  printf '%s\n' '{"id":"2","ts":"2026-01-01T00:00:00Z","kind":"status","to":"owner","title":"not a question","message":"says \"kind\":\"decision\" in passing"}' >> "$f"
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .id)" "$id" || { rm -rf "$T"; return 1; }
  _ask_as alpha-orch alpha --title "second" --option "b::y" >/dev/null
  assert_eq "$(cmd_decide list --json --workspace alpha 2>/dev/null | jq -r .title | tr '\n' ,)" "pick a style,second," || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A MAILBOX WITH NO DECISIONS IS NO DECISIONS, under errexit and pipefail too, whatever the call's shape; one that cannot
# be read is an error (status 1) in every shape.
test_open_json_reads_a_mailbox_with_no_decisions_as_none_under_errexit() {
  rt_mail_cannot_switch "writes a corrupt line into the mailbox file" && return 0
  _decide_fixture
  local f out
  f="$CEL_INBOX_DIR/alpha.jsonl"
  printf '%s\n' '{"id":"1","ts":"2026-01-01T00:00:00Z","kind":"status","to":"owner","message":"hello"}' > "$f"
  # Its own process: errexit is ignored in the suite's own test functions, so set -e there would prove nothing.
  _oj() { # <set options> -> what the shapes print, then "done" when nothing stopped them
    /bin/bash -c "set $1; source \"\$CEL_ROOT/lib/common.sh\"; source \"\$CEL_ROOT/lib/decide.sh\"
      decide_open_json alpha \"$f\" | cat; decide_open_json alpha \"$f\"; x=\"\$(decide_open_json alpha \"$f\")\"; echo done" 2>/dev/null
  }
  assert_eq "$(_oj -euo\ pipefail)" "done" || { rm -rf "$T"; return 1; }
  assert_eq "$(_oj +e)" "done" || { rm -rf "$T"; return 1; }
  chmod 200 "$f"
  if [ -r "$f" ]; then chmod 600 "$f"; rm -rf "$T"; echo "the mailbox is still readable"; return 1; fi
  /bin/bash -c "source \"\$CEL_ROOT/lib/common.sh\"; source \"\$CEL_ROOT/lib/decide.sh\"; decide_open_json alpha \"$f\"" >/dev/null 2>&1 \
    && { chmod 600 "$f"; rm -rf "$T"; echo "an unreadable mailbox read as none without pipefail"; return 1; }
  /bin/bash -c "set -o pipefail; source \"\$CEL_ROOT/lib/common.sh\"; source \"\$CEL_ROOT/lib/decide.sh\"; decide_open_json alpha \"$f\"" >/dev/null 2>&1 \
    && { chmod 600 "$f"; rm -rf "$T"; echo "an unreadable mailbox read as none with pipefail"; return 1; }
  chmod 600 "$f"
  rm -rf "$T"
}

test_reasking_the_same_title_updates_rather_than_duplicates() {
  _decide_fixture
  local a b
  a="$(_ask_as alpha-orch alpha --title "pick a name" --option "ana::short")"
  b="$(_ask_as alpha-orch alpha --title "pick a name" --option "ana::short" --option "bob::shorter")"
  assert_eq "$b" "$a"
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$j" | grep -c . || true)" "1"
  assert_eq "$(printf '%s\n' "$j" | jq -r '.options | length')" "2"
  # a different asker with the same title is a different question
  _ask_as bundle-orch alpha --title "pick a name" >/dev/null
  assert_eq "$(cmd_decide list --json 2>/dev/null | grep -c . || true)" "2"
  rm -rf "$T"
}

test_answer_resolves_and_delivers_only_to_the_asker() {
  _decide_fixture
  CEL_INBOX_ME=w cmd_inbox send gadget-orch "unrelated" --workspace bundle >/dev/null 2>&1
  local before; before="$(cmd_inbox read --for gadget-orch --workspace bundle --all 2>/dev/null)"
  local id; id="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  cmd_decide answer "$id" 1 --by monitor >/dev/null 2>&1
  assert_eq "$(cmd_decide list --json 2>/dev/null)" ""
  local mail; mail="$(cmd_inbox read --for gadget-orch --workspace bundle --all --json 2>/dev/null | jq -c 'select(.message | startswith("ANSWER to"))')"
  assert_contains "$mail" 'ANSWER to \"merge now?\": yes'
  assert_eq "$(printf '%s' "$mail" | jq -r .kind)" "status"
  # nobody else got it, and earlier mail is untouched
  assert_eq "$(cmd_inbox read --for root --workspace bundle --all 2>/dev/null)" ""
  assert_contains "$(cmd_inbox read --for gadget-orch --workspace bundle --all 2>/dev/null)" "$before"
  # the answerer is recorded
  assert_contains "$(rt_mail_filed bundle | jq -c 'select(.kind == "resolution")')" '"by":"monitor"'
  # free text is an answer too
  id="$(_ask_as gadget-orch bundle --title "colour?")"
  cmd_decide answer "$id" "teal, like the logo" --by ana >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for gadget-orch --workspace bundle --all 2>/dev/null)" 'teal, like the logo'
  rm -rf "$T"
}

test_drop_resolves_and_tells_the_asker() {
  _decide_fixture
  local id; id="$(_ask_as alpha-orch alpha --title "old question")"
  cmd_decide drop "$id" --why "superseded" --by ana >/dev/null 2>&1
  assert_eq "$(cmd_decide list --json 2>/dev/null)" ""
  local mail; mail="$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null)"
  assert_contains "$mail" "old question"
  assert_contains "$mail" "superseded"
  rm -rf "$T"
}

test_migrate_dry_run_lists_only_reminders_and_apply_keeps_real_decisions() {
  rt_mail_cannot_switch "rewrites the mailbox file with migrate" && return 0
  _decide_fixture
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  printf '%s\n' \
    '{"id":"1","ts":"2020-01-01T00:00:00Z","from":"steward","to":"root","kind":"blocked","message":"steward: you have 3 UNRESOLVED decision(s)/blocker(s)"}' \
    '{"id":"2","ts":"2020-01-01T00:00:00Z","from":"alpha-orch","to":"root","kind":"decision","message":"which vendor?"}' \
    '{"id":"3","ts":"2020-01-01T00:00:00Z","from":"steward","to":"root","kind":"blocked","message":"REMINDER for ana: recap"}' \
    '{"id":"4","ts":"2020-01-01T00:00:00Z","from":"steward","to":"root","kind":"blocked","message":"STALLED WORKER widget (w:p9)"}' > "$f"
  local out; out="$(cmd_decide migrate 2>/dev/null)"
  assert_contains "$out" "UNRESOLVED"
  assert_contains "$out" "REMINDER"
  if printf '%s' "$out" | grep -q 'which vendor\|STALLED'; then echo "migrate listed a real item"; return 1; fi
  # the dry run wrote nothing
  assert_eq "$(jq -c 'select(.kind == "resolution")' "$f")" ""
  cmd_decide migrate --apply >/dev/null 2>&1
  local open; open="$(cmd_inbox open --for root --workspace alpha 2>/dev/null)"
  assert_contains "$open" "which vendor"
  assert_contains "$open" "STALLED WORKER"
  if printf '%s' "$open" | grep -q 'UNRESOLVED\|REMINDER'; then echo "reminder still open"; return 1; fi
  rm -rf "$T"
}

# A mistyped --workspace must not invent a mailbox nobody lists.
test_ask_refuses_an_unknown_workspace() {
  _decide_fixture
  assert_fails eval '( _ask_as alpha-orch alhpa --title x )'
  [ ! -e "$CEL_INBOX_DIR/alhpa.jsonl" ] || { echo "created a mailbox for a typo"; return 1; }
  rm -rf "$T"
}

# Two orchestrator processes re-asking at once still leave one record.
test_concurrent_reasks_leave_one_record() {
  _decide_fixture
  local i; for i in 1 2 3 4 5 6; do _ask_as alpha-orch alpha --title "same q" >/dev/null & done; wait
  assert_eq "$(cmd_decide list --json 2>/dev/null | grep -c . || true)" "1"
  rm -rf "$T"
}

# All-digit text is an option number only when such an option exists, and
# --text forces free text either way.
test_numeric_free_text_is_an_answer() {
  _decide_fixture
  local id; id="$(_ask_as alpha-orch alpha --title "which year?" --option "now::fast")"
  cmd_decide answer "$id" 2026 --by ana >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null)" ': 2026'
  id="$(_ask_as alpha-orch alpha --title "how many?" --option "one::x")"
  cmd_decide answer "$id" --text 1 --by ana >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null)" '"how many?": 1 '
  rm -rf "$T"
}

# Two answers racing (double-click, two tabs) resolve once and tell the asker once.
test_concurrent_answers_resolve_once() {
  _decide_fixture
  local id; id="$(_ask_as alpha-orch alpha --title "race" --option "a::x")"
  local i; for i in 1 2 3 4 5; do ( cmd_decide answer "$id" 1 --by ana >/dev/null 2>&1 ) & done; wait
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")' | grep -c . || true)" "1"
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.to == "alpha-orch")' | grep -c . || true)" "1"
  rm -rf "$T"
}

# `cel decide answer|withdraw` (bash) checks a question is open and closes
# it under <ws>.decide.lock; `cel inbox resolve` and owner mail (Rust) take
# that lock first too, so neither can land between decide's check and its
# write. While decide holds it, the Rust writers wait; then the question
# closes once, whoever goes first.
test_inbox_resolve_and_owner_mail_wait_for_the_decide_lock() {
  _decide_fixture
  local id rc i
  id="$(_ask_as alpha-orch alpha --title "held" --option "a::x")"
  exec 5>>"$CEL_INBOX_DIR/alpha.decide.lock"; flock 5
  rc=0; timeout 2 "$CEL_ROOT/bin/cel" inbox resolve "$id" --by robot --workspace alpha >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "124" || { exec 5>&-; rm -rf "$T"; return 1; }
  rc=0; timeout 2 "$CEL_ROOT/bin/cel" inbox send owner "a note" --from robot --workspace alpha >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "124" || { exec 5>&-; rm -rf "$T"; return 1; }
  exec 5>&-
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution" or .message == "a note")' | grep -c . || true)" "0" || { rm -rf "$T"; return 1; }
  for i in 1 2 3; do
    ( cmd_decide answer "$id" 1 --by ana >/dev/null 2>&1 ) &
    ( "$CEL_ROOT/bin/cel" inbox resolve "$id" --by robot --workspace alpha >/dev/null 2>&1 ) &
  done
  wait
  assert_eq "$(rt_mail_filed alpha | jq -c --arg id "$id" 'select(.kind == "resolution" and .ref == $id)' | grep -c . || true)" "1" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --option is strict: a number naming no option is refused, not taken as text.
test_answer_option_flag_refuses_a_missing_option() {
  _decide_fixture
  local id; id="$(_ask_as alpha-orch alpha --title "q" --option "a::x")"
  assert_fails eval "( cmd_decide answer $id --option 9 --by ana >/dev/null 2>&1 )"
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .title)" "q"
  cmd_decide answer "$id" --option 1 --by ana >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null)" '"q": a '
  rm -rf "$T"
}

# --option <n> --label <text>: the label the answerer saw beside n. A re-ask
# that moved the options since is refused, before the lock and again under
# it - a re-ask landing between this answer's read and its write included -
# and the question stays open, never answered with what now sits at n.
test_answer_option_label_refuses_a_question_that_changed() {
  _decide_fixture
  local id rec out
  id="$(_ask_as alpha-orch alpha --title "pick a style" --option "flat::quick" --option "glossy::pretty")"
  _ask_as alpha-orch alpha --title "pick a style" --option "glossy::pretty" --option "flat::quick" >/dev/null
  out="$(cmd_decide answer "$id" --option 2 --label glossy --by ana 2>&1)" && { echo "answered a moved option"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: the question changed - option 2 of $id is now \"flat\", not \"glossy\"" || { rm -rf "$T"; return 1; }
  ( cmd_decide answer "$id" --option 3 --label glossy --by ana >/dev/null 2>&1 ) && { echo "answered a missing option"; rm -rf "$T"; return 1; }
  ( cmd_decide answer "$id" --text glossy --label glossy --by ana >/dev/null 2>&1 ) && { echo "--label went with --text"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .id)" "$id" || { rm -rf "$T"; return 1; }
  # the record read before a re-ask, written after it: refused under the lock
  rec="$(_decide_find "$id")"
  _ask_as alpha-orch alpha --title "pick a style" --option "flat::quick" --option "glossy::pretty" >/dev/null
  ( _decide_answer_record "$rec" ana 2 1 "" '{"via":"shell"}' glossy >/dev/null 2>&1 ) && { echo "a re-ask under the read was not caught"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .id)" "$id" || { rm -rf "$T"; return 1; }
  # the label it saw: answered
  cmd_decide answer "$id" --option 1 --label flat --by ana >/dev/null 2>&1 || { echo "the matching label was refused"; rm -rf "$T"; return 1; }
  assert_contains "$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null)" '"pick a style": flat ' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An urgent question sorts first on the dashboard; the flag has to
# survive the round trip through the mailbox, and a re-ask can raise it.
test_urgent_flag_round_trips_and_defaults_off() {
  _decide_fixture
  _ask_as alpha-orch alpha --title "calm one" --option "a::x" >/dev/null
  _ask_as alpha-orch alpha --title "hot one" --option "a::x" --urgent >/dev/null
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$j" | jq -r 'select(.title == "calm one") | .urgent')" "false"
  assert_eq "$(printf '%s\n' "$j" | jq -r 'select(.title == "hot one") | .urgent')" "true"
  _ask_as alpha-orch alpha --title "calm one" --option "a::x" --urgent >/dev/null
  j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$j" | jq -r 'select(.title == "calm one") | .urgent')" "true"
  assert_contains "$(cmd_decide list 2>/dev/null)" "URGENT"
  rm -rf "$T"
}

# A re-ask that does not repeat --urgent is not a downgrade;
# the flag stays until the question is answered.
test_reask_without_urgent_keeps_it_urgent() {
  _decide_fixture
  _ask_as alpha-orch alpha --title "hot one" --option "a::x" --urgent >/dev/null
  _ask_as alpha-orch alpha --title "hot one" --option "a::y" >/dev/null
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$j" | jq -r '.urgent')" "true"
  assert_eq "$(printf '%s\n' "$j" | jq -r '.options[0].tradeoff')" "y"
  rm -rf "$T"
}

# --option <n> --label <text> --if-recommended <n>: the answer the owner was shown as the recommendation. A re-ask
# that moved the recommendation (options unchanged, so the label still matches) is refused under the lock, nothing
# recorded, the question open, and cel says what it recommends now. The matching recommendation is answered.
test_answer_if_recommended_refuses_a_question_that_recommends_something_else() {
  _decide_fixture
  local id out
  id="$(_ask_as alpha-orch alpha --title "pick a style" --option "flat::quick" --option "glossy::pretty" --recommend 2)"
  _ask_as alpha-orch alpha --title "pick a style" --option "flat::quick" --option "glossy::pretty" --recommend 1 >/dev/null
  out="$(cmd_decide answer "$id" --option 2 --label glossy --if-recommended 2 --by ana 2>&1)" && { echo "answered a recommendation that moved"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: the question changed - it recommended option 2, and now recommends option 1 \"flat\"" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .id)" "$id" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null | grep -c 'ANSWER')" "0" || { rm -rf "$T"; return 1; }
  # the answer the owner was shown now: option 1 is the recommendation, with its own label
  cmd_decide answer "$id" --option 1 --label flat --if-recommended 1 --by ana >/dev/null 2>&1 || { echo "the matching recommendation was refused"; rm -rf "$T"; return 1; }
  assert_contains "$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null)" '"pick a style": flat ' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --if-recommended is the check on a recommendation answer, so it goes with --option and --label: given without them it is
# refused, nothing recorded.
test_answer_if_recommended_needs_the_option_and_label_it_checks() {
  _decide_fixture
  local id out; id="$(_ask_as alpha-orch alpha --title "q" --option "a::x" --option "b::y" --recommend 1)"
  out="$(cmd_decide answer "$id" --option 1 --if-recommended 1 --by ana 2>&1)" && { echo "a check with no label was recorded"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: --if-recommended goes with --option <n> --label <text>" || { rm -rf "$T"; return 1; }
  out="$(cmd_decide answer "$id" --text a --if-recommended 1 --by ana 2>&1)" && { echo "a check went with text"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: --if-recommended goes with --option <n> --label <text>" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .id)" "$id" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Going with the recommendation answers the recommended option itself: --if-recommended naming another option than the
# one answered would record that answer as recommended on a card that never recommended it. Refused, nothing recorded.
test_answer_if_recommended_must_be_the_option_answered() {
  _decide_fixture
  local id out; id="$(_ask_as alpha-orch alpha --title "q" --option "a::x" --option "b::y" --recommend 1)"
  out="$(cmd_decide answer "$id" --option 2 --label b --if-recommended 1 --by ana 2>&1)" && { echo "an answer was recorded as recommended on another option"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: --if-recommended 1 is not the option answered (--option 2)" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .id)" "$id" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null | grep -c 'ANSWER')" "0" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- the asker closes its own question ---------------------------------------
# A question settled in chat, made moot by a merge, or replaced by a newer one
# can be closed by the orchestrator that asked it, not only by the owner.
test_withdraw_by_the_asker_resolves_it() {
  _decide_fixture
  local id; id="$(_ask_as alpha-orch alpha --title "still needed?")"
  CEL_INBOX_ME=alpha-orch cmd_decide withdraw "$id" --why "settled in chat" >/dev/null 2>&1
  assert_eq "$(cmd_decide list --json 2>/dev/null)" ""
  local r; r="$(rt_mail_filed alpha | jq -c --arg id "$id" 'select(.kind == "resolution" and .ref == $id)')"
  assert_contains "$r" '"withdrawn":"settled in chat"'
  assert_contains "$r" '"by":"alpha-orch"'
  rm -rf "$T"
}

test_withdraw_by_anyone_else_is_refused() {
  _decide_fixture
  local id; id="$(_ask_as alpha-orch alpha --title "mine to close")"
  assert_fails eval "( CEL_INBOX_ME=bundle-orch cmd_decide withdraw '$id' --why nope >/dev/null 2>&1 )"
  # identity is derived, never a parameter
  assert_fails eval "( CEL_INBOX_ME=bundle-orch cmd_decide withdraw '$id' --why nope --by alpha-orch >/dev/null 2>&1 )"
  assert_fails eval "( CEL_INBOX_ME=alpha-orch cmd_decide withdraw '$id' >/dev/null 2>&1 )"
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .title)" "mine to close"
  rm -rf "$T"
}

test_ask_supersedes_closes_the_old_one_and_links_it() {
  _decide_fixture
  local old new; old="$(_ask_as alpha-orch alpha --title "old shape")"
  new="$(_ask_as alpha-orch alpha --title "new shape" --supersedes "$old")"
  [ -n "$new" ] && [ "$new" != "$old" ] || { echo "no new id"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .title)" "new shape"
  local r; r="$(rt_mail_filed alpha | jq -c --arg id "$old" 'select(.kind == "resolution" and .ref == $id)')"
  assert_eq "$(printf '%s' "$r" | jq -r .superseded_by)" "$new"
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .supersedes)" "$old"
  # another asker's question cannot be superseded
  local theirs; theirs="$(_ask_as bundle-orch alpha --title "theirs")"
  assert_fails eval "( _ask_as alpha-orch alpha --title 'grab' --supersedes '$theirs' )"
  assert_contains "$(cmd_decide list --json 2>/dev/null | jq -r .title)" "theirs"
  rm -rf "$T"
}

# A same-title re-ask updates in place and would silently leave the superseded
# question open. Refused, nothing written.
test_supersedes_with_a_same_title_reask_is_refused() {
  _decide_fixture
  local a b; a="$(_ask_as alpha-orch alpha --title "first")"
  b="$(_ask_as alpha-orch alpha --title "second")"
  local before; before="$(rt_mail_filed alpha | wc -l)"
  assert_fails eval "( _ask_as alpha-orch alpha --title second --supersedes '$a' )"
  assert_fails eval "( _ask_as alpha-orch alpha --title first --supersedes '$a' )"
  assert_eq "$(rt_mail_filed alpha | wc -l)" "$before"
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .title | sort | tr '\n' ,)" "first,second,"
  rm -rf "$T"
}

# The owner's history shows why a question went away.
test_withdraw_reason_is_in_the_resolution_message() {
  _decide_fixture
  local id; id="$(_ask_as alpha-orch alpha --title "why gone?")"
  CEL_INBOX_ME=alpha-orch cmd_decide withdraw "$id" --why "merged in another PR" >/dev/null 2>&1
  assert_contains "$(rt_mail_filed alpha | jq -r 'select(.kind == "resolution") | .message')" "merged in another PR"
  rm -rf "$T"
}

# --- a decision carries enough context to decide from the card ---------------
test_cel113_ask_refuses_without_context() {
  _decide_fixture
  local out
  out="$(CEL_INBOX_ME=alpha-orch cmd_decide ask --workspace alpha --title "no ctx" --option "a::x" 2>&1)" \
    && { echo "ask with no context was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--context"
  assert_contains "$out" "recommend"
  assert_eq "$(cmd_decide list --json 2>/dev/null | grep -c 'no ctx' || true)" "0"
  rm -rf "$T"
}
test_cel113_ask_refuses_thin_or_bare_url_context() {
  _decide_fixture
  assert_fails env CEL_INBOX_ME=alpha-orch bash -c 'source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/decide.sh"; cmd_decide ask --workspace alpha --title "thin" --context "see the PR"' 
  assert_fails env CEL_INBOX_ME=alpha-orch bash -c 'source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/decide.sh"; cmd_decide ask --workspace alpha --title "url" --context "https://example.com/widget/pull/12345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890"'
  assert_eq "$(cmd_decide list --json 2>/dev/null | wc -l | tr -d ' ')" "0"
  rm -rf "$T"
}
test_cel113_ask_accepts_real_context_with_a_url_on_top() {
  _decide_fixture
  local id; id="$(_ask_as alpha-orch alpha --title "ctx ok" --context "$DECIDE_CTX https://example.com/widget/pull/7")"
  [ -n "$id" ] || { echo "real context was refused"; rm -rf "$T"; return 1; }
  # re-asking the same title still updates the one record in place
  local id2; id2="$(_ask_as alpha-orch alpha --title "ctx ok" --context "$DECIDE_CTX and more")"
  assert_eq "$id2" "$id"
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r 'select(.title=="ctx ok") | .context')" "$DECIDE_CTX and more"
  rm -rf "$T"
}

# --- the card's own fields (P3): what happened, the choice, what each option
# does, what happens if ignored, and a key similar asks share ---------------
_card_ask() { # <asker> <title> [extra args] - every card field, effects for both options
  local who="$1" title="$2"; shift 2
  _ask_as "$who" alpha --title "$title" \
    --option "split it::two PRs" --option "merge as is" \
    --happened "The rename landed in one migration and the report job still reads the old column." \
    --choice "Merge the rename as it is, or split it?" \
    --effect "1::Implement runs again, about 30 min; the drop lands next week." \
    --effect "2::Lands now; the 06:00 report fails until it is fixed." \
    --if-ignored "Nothing merges; the run stays parked." \
    --group-key "billing-column-rename" "$@"
}
test_card_fields_round_trip_through_ask_and_list_json() {
  _decide_fixture
  local err; err="$(CEL_INBOX_ME=alpha-orch cmd_decide ask --workspace alpha --context "$DECIDE_CTX" --title "rename column" \
    --option "split it::two PRs" --option "merge as is" --effect "2::Lands now." --effect "1::Runs again." \
    --happened "h" --choice "c?" --if-ignored "i" --group-key "g" 2>&1 >/dev/null)"
  case "$err" in *missing*) echo "a full card was told it is missing something: $err"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"; _decide_fixture
  _card_ask alpha-orch "rename column" >/dev/null
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(jq -r '.happened' <<< "$j")" "The rename landed in one migration and the report job still reads the old column." || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.choice' <<< "$j")" "Merge the rename as it is, or split it?" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.if_ignored' <<< "$j")" "Nothing merges; the run stays parked." || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.group_key' <<< "$j")" "billing-column-rename" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c '[.options[] | [.label, .tradeoff, .effect]]' <<< "$j")" \
    '[["split it","two PRs","Implement runs again, about 30 min; the drop lands next week."],["merge as is","","Lands now; the 06:00 report fails until it is fixed."]]' || { rm -rf "$T"; return 1; }
  local out; out="$(cmd_decide list 2>/dev/null)"
  assert_contains "$out" "happened: The rename landed" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "choice: Merge the rename as it is, or split it?" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "2. merge as is - Lands now; the 06:00 report fails" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "if ignored: Nothing merges" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Optional in this release: a card without them is filed as before, and ask
# names, in one line, which of them it lacks.
test_ask_without_card_fields_still_files_and_names_what_is_missing() {
  _decide_fixture
  local id err
  err="$(CEL_INBOX_ME=alpha-orch cmd_decide ask --workspace alpha --context "$DECIDE_CTX" --title "old shape" \
    --option "a::x" --option "b::y" 2>&1 >/dev/null)"
  id="$(cmd_decide list --json 2>/dev/null | jq -r 'select(.title == "old shape") | .id')"
  [ -n "$id" ] || { echo "a card without the new fields was not filed: $err"; rm -rf "$T"; return 1; }
  local line; line="$(printf '%s\n' "$err" | grep missing)"
  assert_eq "$(printf '%s\n' "$line" | grep -c . || true)" 1 || { echo "$err"; rm -rf "$T"; return 1; }
  local f; for f in --happened --choice --if-ignored "--effect (options 1, 2)"; do
    assert_contains "$line" "$f" || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -c 'select(.title == "old shape") | [has("happened"), has("choice"), has("if_ignored"), has("group_key"), (.options[0] | has("effect"))]')" \
    '[false,false,false,false,false]' || { rm -rf "$T"; return 1; }
  # partly filled: only what is still missing is named; no options, no effects owed
  err="$(CEL_INBOX_ME=alpha-orch cmd_decide ask --workspace alpha --context "$DECIDE_CTX" --title "half" \
    --option "a::x" --option "b::y" --happened "h" --effect "1::does a" 2>&1 >/dev/null)"
  line="$(printf '%s\n' "$err" | grep missing)"
  assert_contains "$line" "--choice" || { echo "$err"; rm -rf "$T"; return 1; }
  assert_contains "$line" "--effect (option 2)" || { echo "$err"; rm -rf "$T"; return 1; }
  case "$line" in *--happened*) echo "named a field it has: $line"; rm -rf "$T"; return 1 ;; esac
  err="$(CEL_INBOX_ME=alpha-orch cmd_decide ask --workspace alpha --context "$DECIDE_CTX" --title "words" \
    --happened "h" --choice "c?" 2>&1 >/dev/null)"
  line="$(printf '%s\n' "$err" | grep missing)"
  assert_contains "$line" "--if-ignored" || { echo "$err"; rm -rf "$T"; return 1; }
  case "$line" in *--effect*) echo "effects owed with no options: $line"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
# A re-ask is the asker's current card: its fields replace the old ones, and
# one it leaves out is gone.
test_reasking_the_same_title_updates_the_card_fields() {
  _decide_fixture
  local a b
  a="$(_card_ask alpha-orch "rename column")"
  b="$(_ask_as alpha-orch alpha --title "rename column" --option "split it::two PRs" --option "merge as is" \
    --happened "Now two jobs read the old column." --choice "Split it?" --effect "1::Runs again." --effect "2::Breaks two jobs.")"
  assert_eq "$b" "$a" || { rm -rf "$T"; return 1; }
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$j" | grep -c . || true)" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c '[.happened, .choice, (.options | map(.effect)), has("if_ignored"), has("group_key")]' <<< "$j")" \
    '["Now two jobs read the old column.","Split it?",["Runs again.","Breaks two jobs."],false,false]' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_ask_refuses_an_effect_for_no_option_and_a_multi_line_choice() {
  _decide_fixture
  local c
  for c in '--effect 3::x' '--effect 0::x' '--effect x' '--effect 1::' '--effect 1::a --effect 1::b'; do
    # shellcheck disable=SC2086
    if (_ask_as alpha-orch alpha --title "bad" --option "a::x" --option "b::y" $c >/dev/null); then
      echo "accepted: $c"; rm -rf "$T"; return 1
    fi
  done
  if (_ask_as alpha-orch alpha --title "bad" --choice "$(printf 'one\ntwo')" >/dev/null); then
    echo "a two-line --choice was accepted"; rm -rf "$T"; return 1
  fi
  assert_eq "$(cmd_decide list --json 2>/dev/null | grep -c . || true)" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --pr links a question to the PR it blocks, repeatable, kept on the
# record so the steward stops calling that PR a worker finding.
test_ask_pr_links_are_stored_on_the_record() {
  _decide_fixture
  _ask_as alpha-orch alpha --title "top up" --pr "widget#7" --pr "gadget#3" >/dev/null
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$j" | jq -r '[.prs[].ref] | join(",")')" "widget#7,gadget#3"
  if (_ask_as alpha-orch alpha --title "bad" --pr "widget7" >/dev/null); then echo "bad --pr accepted"; return 1; fi
  if (_ask_as alpha-orch alpha --title "bad" --pr "a#1#2" >/dev/null); then echo "a#1#2 accepted"; return 1; fi
  if (_ask_as alpha-orch alpha --title "bad" --pr >/dev/null); then echo "missing --pr value accepted"; return 1; fi
  rm -rf "$T"
}

# A re-ask is the current word on which PRs wait - dropping
# --pr unlinks them - and every repo URL form resolves to a PR link.
test_reask_without_pr_unlinks_and_ssh_urls_resolve() {
  _decide_fixture
  printf 'name: alpha\nrepos:\n  - {name: widget, url: "ssh://git@github.com/someone/widget.git"}\n' > "$T/alpha/workspace.yaml"
  _ask_as alpha-orch alpha --title "top up" --pr "widget#7" >/dev/null
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r '.prs[0].url')" "https://github.com/someone/widget/pull/7"
  _ask_as alpha-orch alpha --title "top up" >/dev/null
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -c '.prs')" "[]"
  rm -rf "$T"
}

# --- routing a question to the people who hold its role (B.4, C4) -----------
# alpha declares people; bundle declares none (every workspace on the box today).
#   sam: owner everywhere; jo: qa for atlas; ann: design for atlas.
_decide_people_fixture() {
  _decide_fixture
  cat > "$T/alpha/workspace.yaml" <<'YML'
name: alpha
repos:
  - {name: atlas-web}
products:
  - name: atlas
    repos: [atlas-web]
people:
  - id: sam
    login: sam-example
    roles: [owner]
  - id: jo
    login: jo-example
    products: {atlas: [qa]}
  - id: ann
    login: ann-example
    products: {atlas: [design]}
YML
}
_decide_me() { # <id|""> - this login's person in alpha
  if [ -n "$1" ]; then printf 'me: %s\n' "$1" > "$T/alpha/workspace.local.yaml"
  else rm -f "$T/alpha/workspace.local.yaml"; fi
}
_decide_rec() { # <id> -> the decision record as filed in alpha
  rt_mail_filed alpha | jq -c --arg id "$1" 'select(.id == $id and .kind == "decision")'
}

test_route_goes_to_the_role_holders_of_the_askers_product() {
  _decide_people_fixture
  local id r; id="$(_ask_as atlas-orch alpha --title "ship the qa build?" --topic qa)"
  r="$(_decide_rec "$id")"
  assert_eq "$(jq -r .topic <<< "$r")" "qa" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c .route <<< "$r")" '{"role":"qa","product":"atlas","people":["jo"]}' || { rm -rf "$T"; return 1; }
  # `to` is unchanged, so every existing reader keeps working
  assert_eq "$(jq -r .to <<< "$r")" "owner" || { rm -rf "$T"; return 1; }
  # a lane's mailbox (<p>-<lane>) and a launch's CEL_PRODUCT name the product too
  id="$(_ask_as atlas-ui alpha --title "which palette?" --topic design)"
  assert_eq "$(_decide_rec "$id" | jq -c .route.people)" '["ann"]' || { rm -rf "$T"; return 1; }
  id="$(CEL_PRODUCT=atlas _ask_as root alpha --title "pick qa env" --topic qa)"
  assert_eq "$(_decide_rec "$id" | jq -r .route.product)" "atlas" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_route_falls_back_to_the_owners_and_defaults_to_topic_owner() {
  _decide_people_fixture
  local id; id="$(_ask_as atlas-orch alpha --title "cut a release?" --topic release)"
  assert_eq "$(_decide_rec "$id" | jq -c .route)" '{"role":"release","product":"atlas","people":["sam"]}' || { rm -rf "$T"; return 1; }
  id="$(_ask_as atlas-orch alpha --title "no topic given")"
  assert_eq "$(_decide_rec "$id" | jq -r '.topic + " " + (.route.people | join(","))')" "owner sam" || { rm -rf "$T"; return 1; }
  # merge maps to approver: nobody holds it, so the owners again
  id="$(_ask_as atlas-orch alpha --title "merge it?" --topic merge)"
  assert_eq "$(_decide_rec "$id" | jq -r '.route.role + " " + (.route.people | join(","))')" "approver sam" || { rm -rf "$T"; return 1; }
  local out; out="$(CEL_INBOX_ME=atlas-orch cmd_decide ask --workspace alpha --context "$DECIDE_CTX" --title bad --topic legal 2>&1)" \
    && { echo "an unknown topic was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--topic must be one of product qa design release merge owner" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE BOX TODAY: no people: anywhere, and the owner answers everything from
# the dashboard. Nothing about that changes: no route, --by is still free
# text, anyone may answer or drop, and nothing new is refused.
test_without_people_nothing_is_routed_and_answering_is_unchanged() {
  _decide_fixture
  local id r; id="$(_ask_as bundle-orch bundle --title "unrouted" --topic qa --option "a::x")"
  r="$(rt_mail_filed bundle | jq -c --arg id "$id" 'select(.id == $id)')"
  assert_eq "$(jq -r 'has("route")' <<< "$r")" "false" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -c '[.me, .mine, .answerable]')" '[null,true,true]' || { rm -rf "$T"; return 1; }
  cmd_decide answer "$id" 1 --by dashboard >/dev/null 2>&1 || { echo "the dashboard's answer was refused"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_filed bundle | jq -c 'select(.kind == "resolution")')" '"by":"dashboard"' || { rm -rf "$T"; return 1; }
  id="$(_ask_as bundle-orch bundle --title "drop me")"
  cmd_decide drop "$id" --why moot --by dashboard >/dev/null 2>&1 || { echo "drop was refused"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null)" "" || { rm -rf "$T"; return 1; }
  # the same with people: declared but nobody holding the role, nor an owner
  printf 'name: bundle\npeople:\n  - {id: kim, roles: [design]}\n' > "$T/bundle/workspace.yaml"
  id="$(_ask_as bundle-orch bundle --title "still unrouted" --topic qa)"
  assert_eq "$(rt_mail_filed bundle | jq -c --arg id "$id" 'select(.id == $id) | has("route")')" "false" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_answer_by_must_be_this_logins_person() {
  _decide_people_fixture
  local id out; id="$(_ask_as atlas-orch alpha --title "qa q" --topic qa --option "a::x")"
  _decide_me jo
  out="$(cmd_decide answer "$id" 1 --by bob 2>&1)" && { echo "a foreign --by was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: --by bob is not this login's person (me: jo) - an answer is recorded under who gave it" || { rm -rf "$T"; return 1; }
  out="$(cmd_decide drop "$id" --why x --by bob 2>&1)" && { echo "a foreign --by dropped it"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide drop: --by bob is not this login's person (me: jo)" || { rm -rf "$T"; return 1; }
  # a holder answers, as itself, with or without --by
  cmd_decide answer "$id" 1 --by jo >/dev/null 2>&1 || { echo "the holder was refused"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" '"by":"jo"' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_non_holder_is_refused_and_an_owner_override_is_recorded() {
  _decide_people_fixture
  local id out; id="$(_ask_as atlas-orch alpha --title "qa q" --topic qa --option "a::x")"
  _decide_me ann
  out="$(cmd_decide answer "$id" 1 2>&1)" && { echo "a non-holder answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: $id is routed to qa for atlas (jo); this login is ann - only they or an owner answer it" || { rm -rf "$T"; return 1; }
  ( cmd_decide drop "$id" --why x >/dev/null 2>&1 ) && { echo "a non-holder dropped it"; rm -rf "$T"; return 1; }
  # a login that names no person cannot answer a routed question
  _decide_me ""
  out="$(cmd_decide answer "$id" 1 --by dashboard 2>&1)" && { echo "a me-less login answered a routed question"; rm -rf "$T"; return 1; }
  assert_contains "$out" "this login names no person" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .title)" "qa q" || { rm -rf "$T"; return 1; }
  # an owner may answer anyone's question; the record says it was an override
  _decide_me sam
  cmd_decide answer "$id" 1 >/dev/null 2>&1 || { echo "the owner was refused"; rm -rf "$T"; return 1; }
  assert_contains "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" '"by":"sam (owner)"' || { rm -rf "$T"; return 1; }
  assert_contains "$(cmd_inbox read --for atlas-orch --workspace alpha --all 2>/dev/null)" 'from sam (owner)' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An agent never answers or drops an owner question, whatever --by says and
# whatever its shell exports. Core keeps relaying, only on an unrouted one.
test_an_agent_is_refused_and_core_relays_only_unrouted() {
  _decide_people_fixture
  local id out; id="$(_ask_as atlas-orch alpha --title "qa q" --topic qa --option "a::x")"
  _decide_me jo
  out="$(CEL_ROLE=solo cmd_decide answer "$id" 1 2>&1)" && { echo "an agent answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: an agent does not answer an owner question - atlas-orch waits for a person" || { rm -rf "$T"; return 1; }
  ( CEL_ROLE=solo cmd_decide drop "$id" --why x >/dev/null 2>&1 ) && { echo "an agent dropped"; rm -rf "$T"; return 1; }
  ( CEL_ROLE=core cmd_decide answer "$id" 1 >/dev/null 2>&1 ) && { echo "core answered a routed question"; rm -rf "$T"; return 1; }
  # the role its LAUNCH carries counts, not what its shell now says
  local P="$T/proc"; mkdir -p "$P/$PPID" "$P/4242"
  printf '%s\0' CEL_ROLE=solo CEL_PRODUCT=atlas > "$P/4242/environ"
  printf '4242 (omp) S 1 1 1' > "$P/4242/stat"
  printf '%s\0' HOME=/h > "$P/$PPID/environ"
  printf '%s (bash) S 4242 1 1' "$PPID" > "$P/$PPID/stat"
  ( CEL_PROC_DIR="$P" cmd_decide answer "$id" 1 >/dev/null 2>&1 ) && { echo "an agent that unset CEL_ROLE answered"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r 'select(.workspace == "alpha") | .title')" "qa q" || { rm -rf "$T"; return 1; }
  # core relays the owner's word on an unrouted question, as today
  local u; u="$(_ask_as bundle-orch bundle --title "unrouted" --option "a::x")"
  CEL_ROLE=core cmd_decide answer "$u" 1 >/dev/null 2>&1 || { echo "core could not relay an unrouted answer"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed bundle | jq -r --arg id "$u" 'select(.kind == "resolution" and .ref == $id) | .via')" core || { rm -rf "$T"; return 1; }
  # the asking agent still withdraws its own routed question
  CEL_ROLE=solo CEL_INBOX_ME=atlas-orch cmd_decide withdraw "$id" --why "settled" >/dev/null 2>&1 || { echo "the asker could not withdraw"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null)" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN AGENT THAT SHED ITS ROLE IS STILL NOT A PERSON. An orphan that dropped
# CEL_ROLE (env -u, setsid, a background job outliving its launch) but kept
# the rest of its agent identity is refused, answer and drop alike, and
# nothing is recorded.
test_a_detached_agent_with_leftover_identity_cannot_answer_or_drop() {
  _decide_fixture
  local id out v
  id="$(_ask_as alpha-orch alpha --title "ship it?" --option "yes::now")"
  for v in CEL_PRODUCT=alpha CEL_INBOX_ME=alpha-orch CEL_TEAM=f1 CEL_TEAM_ROLE=builder CEL_TEAM_MEMBER=alpha-f1-b; do
    out="$( export "${v?}"; cmd_decide answer "$id" 1 2>&1)" && { echo "answered carrying $v"; rm -rf "$T"; return 1; }
    assert_contains "$out" "cel decide answer: this process carries $v but no agent role" || { rm -rf "$T"; return 1; }
    out="$( export "${v?}"; cmd_decide drop "$id" --why moot 2>&1)" && { echo "dropped carrying $v"; rm -rf "$T"; return 1; }
    assert_contains "$out" "cel decide drop: this process carries $v but no agent role" || { rm -rf "$T"; return 1; }
  done
  # a real orphan: its own session, its role gone, its product kept
  setsid env -u CEL_ROLE CEL_PRODUCT=alpha "$CEL_ROOT/bin/cel" decide answer "$id" 1 </dev/null >"$T/orphan.out" 2>&1 \
    && { echo "a detached orphan answered"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/orphan.out")" "carries CEL_PRODUCT=alpha but no agent role" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .title)" "ship it?" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A PERSON ANSWERS FROM THEIR OWN TERMINAL. From a shell, answer and drop
# need a terminal on stdin (necessary, not sufficient: see the next test): a
# piped, detached or background process is not a person at a keyboard. Each
# resolution records how it was given: shell here (the dashboard and Focus
# Flow have their own tests).
test_a_shell_answer_needs_a_terminal_and_records_how_it_was_given() {
  _decide_fixture
  local id d out
  id="$(_ask_as alpha-orch alpha --title "ship it?" --option "yes::now")"
  out="$(CEL_DECIDE_TTY=0 cmd_decide answer "$id" 1 --by ana 2>&1)" && { echo "answered with no terminal"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide answer: no terminal on stdin" || { rm -rf "$T"; return 1; }
  out="$(CEL_DECIDE_TTY=0 cmd_decide drop "$id" --why moot 2>&1)" && { echo "dropped with no terminal"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide drop: no terminal on stdin" || { rm -rf "$T"; return 1; }
  # without the suite's stand-in the real stdin decides: a pipe is none
  out="$(unset CEL_DECIDE_TTY; echo | cmd_decide answer "$id" 1 2>&1)" && { echo "a piped answer was taken"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no terminal on stdin" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" "" || { rm -rf "$T"; return 1; }
  # at a terminal: answered, and the record says it came from a shell
  cmd_decide answer "$id" 1 --by ana >/dev/null 2>&1 || { echo "a person at a terminal was refused"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -r 'select(.kind == "resolution") | [.by, .via] | join(" ")')" "ana shell" || { rm -rf "$T"; return 1; }
  d="$(_ask_as alpha-orch alpha --title "drop me")"
  cmd_decide drop "$d" --why moot --by ana >/dev/null 2>&1 || { echo "a drop at a terminal was refused"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -r --arg id "$d" 'select(.kind == "resolution" and .ref == $id) | .via')" shell || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A TERMINAL IS NOT A PERSON. Past the terminal, a shell answer needs an
# unbroken chain of parents, none of them in an agent's cgroup, up to a
# place a person opens a shell (here a Rex pane: the `rex` server's child)
# that is not recorded as an agent's pane. Each attack keeps a terminal
# (CEL_DECIDE_TTY=1) and is still refused, recording nothing:
#   - the fake-terminal daemon (a python double fork, setsid, pty.fork, its
#     environment stripped): reparented, and still in the agent's cgroup;
#   - a process detached into a cgroup of its own: its parent is the service
#     manager, a subreaper, or init;
#   - a shell in a Rex pane a launch receipt names as an agent's (its block,
#     or a session the agent holds whole).
# The process tree is a fixture (CEL_PROC_DIR, honoured under the suite).
_dp() { # <pid> <comm> <ppid> <cgroup> [environ entries...]
  local d="$T/proc/$1"; mkdir -p "$d"
  printf '%s\n' "$2" > "$d/comm"
  printf '%s (%s) S %s 1 1' "$1" "$2" "$3" > "$d/stat"
  printf '0::%s\n' "$4" > "$d/cgroup"
  shift 4; : > "$d/environ"
  [ $# -eq 0 ] || printf '%s\0' "$@" > "$d/environ"
}
_DP_USER=/user.slice/user-1000.slice/user@1000.service
_dp_rex_pane() { # <REX_BLOCK> <REX_SESSION> - this cel in a shell in a Rex pane
  rm -rf "$T/proc"
  _dp "$$" bash 5001 "$_DP_USER/app.slice/cel-rex-server-1.scope"
  _dp 5001 zsh 5000 "$_DP_USER/app.slice/cel-rex-server-1.scope" "REX_BLOCK=$1" "REX_SESSION=$2"
  _dp 5000 rex 1305 "$_DP_USER/app.slice/cel-rex-server-1.scope"
  _dp 1305 systemd 1 "$_DP_USER/init.scope"
}
test_a_shell_answer_needs_a_persons_session_not_just_a_terminal() {
  _decide_fixture
  local id out agent="$_DP_USER/cel.slice/cel-agents.slice/cel-agent-alpha-orch-1-2.scope"
  export CEL_REX_STATE="$T/rex"; mkdir -p "$CEL_REX_STATE"
  printf '{"name":"alpha-orch","rex_session":"session:orch","rex_block":"block:orch","rex_scope":"session"}' > "$CEL_REX_STATE/alpha-orch.json"
  printf '{"name":"alpha-pr-1-review","rex_session":"session:orch","rex_block":"block:review","rex_scope":"window"}' > "$CEL_REX_STATE/alpha-pr-1-review.json"
  id="$(_ask_as alpha-orch alpha --title "ship it?" --option "yes::now")"
  _da() { ( CEL_PROC_DIR="$T/proc" cmd_decide answer "$id" 1 --by ana ) 2>&1; }
  # the fake-terminal daemon: its parent gone to the service manager, its
  # cgroup still the agent's
  rm -rf "$T/proc"; _dp "$$" python3 1305 "$agent"; _dp 1305 systemd 1 "$_DP_USER/init.scope"
  out="$(_da)" && { echo "the pty daemon answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "runs in an agent's cgroup" || { rm -rf "$T"; return 1; }
  # an agent's child, setsid'd but not yet reparented: its agent's cgroup again
  rm -rf "$T/proc"; _dp "$$" bash 6001 "$_DP_USER/app.slice/x.scope"; _dp 6001 pi 5000 "$agent"; _dp 5000 rex 1305 "$_DP_USER/app.slice/cel-rex-server-1.scope"
  out="$(_da)" && { echo "an agent's child answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "runs in an agent's cgroup" || { rm -rf "$T"; return 1; }
  # detached into a cgroup of its own: reparented to the service manager, or to init
  rm -rf "$T/proc"; _dp "$$" bash 1305 "$_DP_USER/app.slice/run-x.scope"; _dp 1305 systemd 1 "$_DP_USER/init.scope"
  out="$(_da)" && { echo "a detached process answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "reparented to the service manager" || { rm -rf "$T"; return 1; }
  rm -rf "$T/proc"; _dp "$$" bash 1 "/system.slice/x.scope"
  out="$(_da)" && { echo "an orphan of init answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "reparented to init" || { rm -rf "$T"; return 1; }
  # a Rex pane recorded as an agent's: its own block, or a session it holds whole
  _dp_rex_pane block:review session:elsewhere
  out="$(_da)" && { echo "an agent's Rex pane answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "alpha-pr-1-review's, an agent's" || { rm -rf "$T"; return 1; }
  _dp_rex_pane block:other session:orch
  out="$(_da)" && { echo "a pane in an agent's session answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "alpha-orch's, an agent's" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" "" || { rm -rf "$T"; return 1; }
  # a person's own Rex pane: answered, from a shell
  _dp_rex_pane block:mine session:mine
  out="$(_da)" || { echo "a person's Rex pane was refused: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -r 'select(.kind == "resolution") | .via')" shell || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A process in a scope that holds omp's worker daemon is no person's shell. It
# is an agent's own or a service another agent started, so the refusal says that
# and names no agent.
test_a_daemon_child_is_refused_as_omp_s_shared_services_not_its_scopes_agent() {
  _decide_fixture
  local id out agent="$_DP_USER/cel.slice/cel-agents.slice/cel-agent-widget-orch-1796905532-55684.scope"
  id="$(_ask_as alpha-orch alpha --title "ship it?" --option "yes::now")"
  _da() { ( CEL_PROC_DIR="$T/proc" cmd_decide answer "$id" 1 --by ana ) 2>&1; }
  rm -rf "$T/proc"; _dp "$$" bash 7001 "$agent"; _dp 7001 omp 1 "$agent"
  printf 'omp\0__omp_worker_daemon\0' > "$T/proc/7001/cmdline"
  out="$(_da)" && { echo "a daemon's child answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "omp's shared services" || { rm -rf "$T"; return 1; }
  case "$out" in *widget-orch*) echo "the refusal named the scope's agent: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}

# A PRODUCT'S SESSION IS AGENT TERRITORY, whatever its windows are. A reviewer's
# window in a session with no session-scoped receipt, and a product record that
# names a session no receipt is left in: a person's shell in either is an agent's
# pane, so its answer is refused. A person's own pane is still answered.
test_decide_counts_a_shell_in_a_product_session_as_an_agents() {
  _decide_fixture
  local id out
  export CEL_REX_STATE="$T/rex"; mkdir -p "$CEL_REX_STATE"
  printf '{"name":"alpha-pr-1-review","rex_session":"session:window","rex_block":"block:review","rex_scope":"window","rex_window":"window:review","rex_host":"alpha-orch"}' > "$CEL_REX_STATE/alpha-pr-1-review.json"
  rex_product_session_write alpha gadget session:recorded gadget adopted
  id="$(_ask_as alpha-orch alpha --title "ship it?" --option "yes::now")"
  _da() { ( CEL_PROC_DIR="$T/proc" cmd_decide answer "$id" 1 --by ana ) 2>&1; }
  rm -rf "$T/proc"; _dp_rex_pane block:owner session:window
  out="$(_da)" && { echo "a shell in a reviewer's product session answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "alpha-pr-1-review's, an agent's" || { rm -rf "$T"; return 1; }
  rm -rf "$T/proc"; _dp_rex_pane block:owner session:recorded
  out="$(_da)" && { echo "a shell in a recorded product session answered"; rm -rf "$T"; return 1; }
  assert_contains "$out" "the Rex pane it runs in is in a product's session, an agent's" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T/proc"; _dp_rex_pane block:mine session:mine
  out="$(_da)" || { echo "a person's Rex pane was refused: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -r 'select(.kind == "resolution") | .via')" shell || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE SEAMS ARE THE SUITE'S. "Under the suite" is decided by ancestry
# (cel_under_suite), never by a variable: a process detached from the runner
# - as a script an agent starts would be - with CEL_DECIDE_TTY=1, a person's
# process tree in CEL_PROC_DIR and the suite's fence all exported gets none
# of them, and its answer is refused.
test_decide_test_seams_count_only_under_the_suite() {
  _decide_fixture
  local id
  id="$(_ask_as alpha-orch alpha --title "ship it?" --option "yes::now")"
  _dp_rex_pane block:mine session:mine
  [ -n "${CEL_SUITE_FENCE:-}" ] || { echo "the suite's fence is not exported"; rm -rf "$T"; return 1; }
  run_outside_suite "$T/out" env CEL_DECIDE_TTY=1 CEL_PROC_DIR="$T/proc" "$CEL_ROOT/bin/cel" decide answer "$id" 1 --by ana || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/out.rc")" 1 || { echo "answered outside the suite: $(cat "$T/out")"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "no terminal on stdin" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_list_narrows_to_mine_a_person_and_a_topic() {
  _decide_people_fixture
  _ask_as atlas-orch alpha --title "for jo" --topic qa >/dev/null
  _ask_as atlas-orch alpha --title "for ann" --topic design >/dev/null
  _ask_as bundle-orch bundle --title "for anyone" >/dev/null
  _decide_me jo
  # mine: routed to me, or to nobody (anyone may answer those)
  assert_eq "$(cmd_decide list --json --mine 2>/dev/null | jq -r .title | sort | tr '\n' ,)" "for anyone,for jo," || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json --for ann 2>/dev/null | jq -r .title | sort | tr '\n' ,)" "for ann,for anyone," || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json --topic design 2>/dev/null | jq -r .title)" "for ann" || { rm -rf "$T"; return 1; }
  # an unrouted question with no --topic is topic owner
  assert_eq "$(cmd_decide list --json --topic owner 2>/dev/null | jq -r .title)" "for anyone" || { rm -rf "$T"; return 1; }
  assert_contains "$(cmd_decide list --mine 2>/dev/null)" "routed to qa for atlas (jo)" || { rm -rf "$T"; return 1; }
  # what this login may answer, said per record for the dashboard
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r 'select(.workspace == "alpha") | "\(.title)=\(.me) \(.mine) \(.answerable)"' | sort | tr '\n' ,)" \
    "for ann=jo false false,for jo=jo true true," || { rm -rf "$T"; return 1; }
  _decide_me ""
  local out; out="$(cmd_decide list --mine 2>&1)" && { echo "--mine with no me listed something"; rm -rf "$T"; return 1; }
  assert_contains "$out" "names no person" || { rm -rf "$T"; return 1; }
  ( cmd_decide list --topic legal >/dev/null 2>&1 ) && { echo "list took an unknown topic"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# GROUPING: one asker's asks in one workspace sharing a --group-key read as
# one entry - one line with its count, its asks under it - and sit together,
# at the oldest one's place; --json says the same per record. A key alone,
# or no key, reads as before.
test_list_groups_asks_sharing_a_key_into_one_line_with_its_count() {
  _decide_fixture
  local a b c
  a="$(_ask_as alpha-orch alpha --title "PR #1 wants Node 22" --option "upgrade::now" --group-key node-22)"
  _ask_as alpha-orch alpha --title "unrelated" --option "x::y" >/dev/null
  b="$(_ask_as alpha-orch alpha --title "PR #2 wants Node 22" --option "upgrade::now" --group-key node-22 \
    --happened "Two PRs need the same major upgrade.")"
  c="$(_ask_as bundle-orch bundle --title "PR #3 wants Node 22" --option "upgrade::now" --group-key node-22)"
  _ask_as alpha-orch alpha --title "alone" --option "x::y" --group-key solo-key >/dev/null
  local out; out="$(cmd_decide list 2>/dev/null)"
  assert_eq "$(grep -c '^\[group node-22\]' <<< "$out" || true)" 1 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$(grep '^\[group node-22\]' <<< "$out")" "alpha alpha-orch 2 asks" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "    [$a] alpha-orch " || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "    [$b] alpha-orch " || { echo "$out"; rm -rf "$T"; return 1; }
  # the group's card, once: the newest ask's
  assert_eq "$(grep -c 'happened: Two PRs need' <<< "$out" || true)" 1 || { echo "$out"; rm -rf "$T"; return 1; }
  # a key no other ask in its workspace shares is an ordinary entry
  assert_contains "$out" "[$c] bundle bundle-orch" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "group: solo-key" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "alpha-orch 0m: unrelated" || { echo "$out"; rm -rf "$T"; return 1; }
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(jq -c --arg a "$a" 'select(.id == $a) | .group' <<< "$j")" "{\"key\":\"node-22\",\"count\":2,\"ids\":[\"$a\",\"$b\"]}" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c --arg c "$c" 'select(.id == $c) | .group.count' <<< "$j")" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c 'select(.title == "unrelated") | has("group")' <<< "$j")" false || { rm -rf "$T"; return 1; }
  # the two sit together
  assert_eq "$(jq -r .id <<< "$j" | grep -A1 -x "$a" | tail -1)" "$b" || { echo "$j"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A KEY IS NO HIDING PLACE: another asker's ask under the same key, or a
# question beside a notice on one key, is an entry of its own, every card
# and option visible.
test_list_never_groups_across_askers_or_a_question_with_a_notice() {
  _decide_fixture
  local a b n
  a="$(_ask_as alpha-orch alpha --title "spend more?" --option "yes::pay" --group-key sandbox-spend-2026-12)"
  b="$(_ask_as beta-orch alpha --title "park me here" --option "hidden::option" --group-key sandbox-spend-2026-12)"
  n="$(CEL_INBOX_ME=alpha-orch cmd_decide notice spend --workspace alpha --title "spend passed USD 50" --group-key sandbox-spend-2026-12 2>/dev/null)"
  [ -n "$n" ] || { echo "the notice was not filed"; rm -rf "$T"; return 1; }
  local out; out="$(cmd_decide list 2>/dev/null)"
  case "$out" in *"[group "*) echo "grouped across askers or kinds: $out"; rm -rf "$T"; return 1 ;; esac
  local id; for id in "$a" "$b" "$n"; do
    assert_contains "$out" "[$id] alpha " || { echo "$out"; rm -rf "$T"; return 1; }
  done
  assert_contains "$out" "1. hidden - option" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -s -c 'map(.group.count)')" '[1,1,1]' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A ROUTINE NOTICE: filed by `cel decide notice <kind>`, a decision record
# with routine: true and its kind, no options and nothing recommended - it
# never asks the owner to choose. A repeat is the same notice; one click
# (drop "already done") closes it like any card. Only the listed kinds, and
# never a sender named by a flag.
test_a_choice_within_agent_authority_is_a_routine_notice() {
  _decide_fixture
  CEL_INBOX_ME=alpha-orch cmd_decide notice choice --workspace alpha --title 'Split the build into two waves' >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json | jq -c '[.asker,.routine,.notice,.options]')" '["alpha-orch",true,"choice",[]]' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_notice_is_filed_routine_with_its_kind_and_asks_for_no_choice() {
  _decide_fixture
  local id again
  id="$(CEL_INBOX_ME=alpha-orch cmd_decide notice landed --workspace alpha --title "PR #7 landed" --happened "merged at abc123" 2>/dev/null)"
  [ -n "$id" ] || { echo "notice printed no id"; rm -rf "$T"; return 1; }
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(jq -c '[.routine, .notice, .options, .recommended, .asker, .happened, .title]' <<< "$j")" \
    '[true,"landed",[],null,"alpha-orch","merged at abc123","PR #7 landed"]' || { rm -rf "$T"; return 1; }
  assert_contains "$(cmd_decide list 2>/dev/null)" "NOTICE (landed) PR #7 landed" || { rm -rf "$T"; return 1; }
  again="$(CEL_INBOX_ME=alpha-orch cmd_decide notice landed --workspace alpha --title "PR #7 landed" --happened "merged at def456" 2>/dev/null)"
  assert_eq "$again" "$id" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r '[.happened, .routine] | @tsv')" "$(printf 'merged at def456\ttrue')" || { rm -rf "$T"; return 1; }
  local out; out="$(cmd_decide drop "$id" --why "already done" --by ana 2>&1)" || { echo "the one-click close was refused: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null)" "" || { rm -rf "$T"; return 1; }
  local k; for k in Landed blocked down ceiling escalation; do
    ( CEL_INBOX_ME=alpha-orch cmd_decide notice "$k" --workspace alpha --title x >/dev/null 2>&1 ) \
      && { echo "a notice of kind '$k' was filed"; rm -rf "$T"; return 1; }
  done
  ( CEL_INBOX_ME=alpha-orch cmd_decide notice landed --workspace nowhere --title x >/dev/null 2>&1 ) \
    && { echo "a notice went to an unknown workspace"; rm -rf "$T"; return 1; }
  # the sender is who you are: no flag names another
  ( CEL_INBOX_ME=alpha-orch cmd_inbox notice landed --workspace alpha --title x --from beta-orch >/dev/null 2>&1 ) \
    && { echo "cel inbox notice took --from"; rm -rf "$T"; return 1; }
  ( CEL_INBOX_ME=alpha-orch cmd_decide notice landed --workspace alpha --title x --from beta-orch >/dev/null 2>&1 ) \
    && { echo "cel decide notice took --from"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null)" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A NOTICE NEVER REPLACES A QUESTION: one under the title of an open
# question is refused, and the question stays exactly as it was - options,
# card and all - until its asker withdraws it.
test_a_notice_under_an_open_questions_title_is_refused_until_it_is_withdrawn() {
  _decide_fixture
  local q out
  q="$(_ask_as alpha-orch alpha --title "rebased onto main" --option "ok::fine")"
  out="$(CEL_INBOX_ME=alpha-orch cmd_decide notice rebased --workspace alpha --title "rebased onto main" 2>&1)" \
    && { echo "a notice replaced an open question: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide withdraw $q" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -c '[.id, has("routine"), (.options | length)]')" "[\"$q\",false,1]" || { rm -rf "$T"; return 1; }
  CEL_INBOX_ME=alpha-orch cmd_decide withdraw "$q" --why "it was only news" >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  local n; n="$(CEL_INBOX_ME=alpha-orch cmd_decide notice rebased --workspace alpha --title "rebased onto main" 2>/dev/null)"
  [ -n "$n" ] && [ "$n" != "$q" ] || { echo "no new notice after the withdraw: '$n'"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN OWNER TO-DO (cel decide todo): something only he can do, no choice to
# make. The asker marks it - a todo record, `todo: true`, no options, what
# happened as its context - and it is refused without a title or a plain
# English account of what happened. Not a question, not a routine notice.
TODO_HAPPENED="Production payments need three steps in the payment dashboard that only the account owner can take."
_todo_as() { # <asker> <ws> args...
  local who="$1" ws="$2"; shift 2
  CEL_INBOX_ME="$who" cmd_decide todo --workspace "$ws" "$@" 2>/dev/null
}
test_a_todo_is_filed_as_its_own_kind_and_needs_a_title_and_what_happened() {
  _decide_fixture
  local out
  out="$( ( CEL_INBOX_ME=alpha-orch cmd_decide todo --workspace alpha --happened "$TODO_HAPPENED" ) 2>&1)" \
    && { echo "a to-do without a title was filed"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--title is required" || { rm -rf "$T"; return 1; }
  out="$( ( CEL_INBOX_ME=alpha-orch cmd_decide todo --workspace alpha --title "Do the dashboard steps" ) 2>&1)" \
    && { echo "a to-do without what happened was filed"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--happened needs plain English" || { rm -rf "$T"; return 1; }
  ( CEL_INBOX_ME=alpha-orch cmd_decide todo --workspace alpha --title "Do the dashboard steps" \
    --happened "see https://example.invalid/a-very-long-page/about/the/provider/steps/to/take" >/dev/null 2>&1 ) \
    && { echo "a bare URL counted as what happened"; rm -rf "$T"; return 1; }
  ( CEL_INBOX_ME=alpha-orch cmd_decide todo --workspace alpha --title "Do the dashboard steps" --happened "$TODO_HAPPENED" \
    --link http://example.invalid/plain >/dev/null 2>&1 ) && { echo "a plain http link was taken"; rm -rf "$T"; return 1; }
  # an action is never cut on its way to him, so one with no room is refused,
  # with its length - an emoji is two, as Focus Flow counts
  out="$( ( CEL_INBOX_ME=alpha-orch cmd_decide todo --workspace alpha --title "Do the dashboard steps" --happened "$TODO_HAPPENED" \
    --action "$(printf '%01899d' 0)😀" ) 2>&1)" && { echo "an action with no room was filed"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--action is 1901 characters, and Focus Flow has room for 1900" || { rm -rf "$T"; return 1; }
  # and where this shell counts an emoji as one
  out="$( ( export LC_ALL=C.UTF-8; CEL_INBOX_ME=alpha-orch cmd_decide todo --workspace alpha --title "Do the dashboard steps" --happened "$TODO_HAPPENED" \
    --action "$(printf '😀%.0s' $(seq 951))" ) 2>&1)" && { echo "951 emoji were filed as an action"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--action is 1902 characters" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null)" "" || { rm -rf "$T"; return 1; }
  local id; id="$(_todo_as alpha-orch alpha --title "Do the dashboard steps" --happened "$TODO_HAPPENED" \
    --action "Open the payment dashboard and finish the three production steps" \
    --link https://example.invalid/provider-steps --urgent --group-key provider-steps)"
  [ -n "$id" ] || { echo "todo printed no id"; rm -rf "$T"; return 1; }
  local j; j="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(jq -c '[.todo, .options, .recommended, .asker, .title, .happened, .context, .action, .link, .urgent, .group_key, has("routine")]' <<< "$j")" \
    "[true,[],null,\"alpha-orch\",\"Do the dashboard steps\",\"$TODO_HAPPENED\",\"$TODO_HAPPENED\",\"Open the payment dashboard and finish the three production steps\",\"https://example.invalid/provider-steps\",true,\"provider-steps\",false]" \
    || { rm -rf "$T"; return 1; }
  out="$(cmd_decide list 2>/dev/null)"
  assert_contains "$out" "URGENT TO-DO Do the dashboard steps" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "action: Open the payment dashboard" || { rm -rf "$T"; return 1; }
  case "$out" in *NOTICE*|*"context:"*) echo "listed as a notice, or what happened twice: $out"; rm -rf "$T"; return 1 ;; esac
  # the same title while open updates it
  assert_eq "$(_todo_as alpha-orch alpha --title "Do the dashboard steps" --happened "$TODO_HAPPENED Two are done.")" "$id" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r '[.todo, .happened, (has("action"))] | @tsv')" "$(printf 'true\t%s Two are done.\tfalse' "$TODO_HAPPENED")" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A to-do and a question never turn into each other under one title: the
# open one is withdrawn first. A notice never replaces a to-do either.
test_a_todo_and_a_question_or_notice_never_share_an_open_title() {
  _decide_fixture
  local q t out
  q="$(_ask_as alpha-orch alpha --title "top up the model credit" --option "yes::pay")"
  out="$(CEL_INBOX_ME=alpha-orch cmd_decide todo --workspace alpha --title "top up the model credit" --happened "$TODO_HAPPENED" 2>&1)" \
    && { echo "a to-do replaced an open question"; rm -rf "$T"; return 1; }
  assert_contains "$out" "is open as a question ($q)" || { echo "$out"; rm -rf "$T"; return 1; }
  CEL_INBOX_ME=alpha-orch cmd_decide withdraw "$q" --why "it is a to-do" >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  t="$(_todo_as alpha-orch alpha --title "top up the model credit" --happened "$TODO_HAPPENED")"
  [ -n "$t" ] && [ "$t" != "$q" ] || { echo "no new to-do after the withdraw"; rm -rf "$T"; return 1; }
  ( _ask_as alpha-orch alpha --title "top up the model credit" --option "yes::pay" >/dev/null ) && { echo "a question replaced an open to-do"; rm -rf "$T"; return 1; }
  ( CEL_INBOX_ME=alpha-orch cmd_decide notice landed --workspace alpha --title "top up the model credit" >/dev/null 2>&1 ) \
    && { echo "a notice replaced an open to-do"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -c '[.id, .todo, (.options | length), has("routine")]')" "[\"$t\",true,0,false]" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

_todo_res() { # <id> - its resolution in alpha, the to-do fields
  rt_mail_filed alpha | jq -c --arg id "$1" 'select(.kind == "resolution" and .ref == $id) | {by, via, answer, outcome, task, reason, text}'
}
# HIS THREE ANSWERS, from a shell: task (made a task of it), not_for_me
# (with his reason), done. Each closes it, is kept on the resolution, and is
# mailed to the asker as `TO-DO "<title>": ...`. A question's answer is no
# answer to a to-do.
test_a_todo_is_answered_task_not_for_me_or_done_and_the_asker_is_told() {
  _decide_fixture
  local a b c out mail
  a="$(_todo_as alpha-orch alpha --title "Add the production payments key" --happened "$TODO_HAPPENED" --action "Paste the key into the secrets store")"
  b="$(_todo_as alpha-orch alpha --title "Sign the hosting terms" --happened "$TODO_HAPPENED")"
  c="$(_todo_as alpha-orch alpha --title "Top up the credit" --happened "$TODO_HAPPENED")"
  for out in 1 "--option 1" "--text yes" "ship it"; do
    # shellcheck disable=SC2086 # each form is its argv
    ( cmd_decide answer "$a" $out --by ana >/dev/null 2>&1 ) && { echo "a to-do took '$out'"; rm -rf "$T"; return 1; }
  done
  out="$( ( cmd_decide answer "$b" not_for_me --by ana ) 2>&1)" && { echo "not_for_me without a reason"; rm -rf "$T"; return 1; }
  assert_contains "$out" "needs --reason" || { rm -rf "$T"; return 1; }
  ( cmd_decide answer "$a" task --task-id 9 --by ana >/dev/null 2>&1 ) && { echo "a task id was taken from a shell"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" "" || { rm -rf "$T"; return 1; }
  cmd_decide answer "$a" task --by ana >/dev/null 2>&1 || { echo "task was refused"; rm -rf "$T"; return 1; }
  cmd_decide answer "$b" not_for_me --reason "the lead signs those" --text "ask sam" --by ana >/dev/null 2>&1 || { echo "not_for_me was refused"; rm -rf "$T"; return 1; }
  cmd_decide answer "$c" done --by ana >/dev/null 2>&1 || { echo "done was refused"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(_todo_res "$a")" '{"by":"ana","via":"shell","answer":"made a task: Paste the key into the secrets store","outcome":"task","task":{"name":"Paste the key into the secrets store"},"reason":null,"text":null}' || { rm -rf "$T"; return 1; }
  assert_eq "$(_todo_res "$b")" '{"by":"ana","via":"shell","answer":"not for me: the lead signs those - ask sam","outcome":"not_for_me","task":null,"reason":"the lead signs those","text":"ask sam"}' || { rm -rf "$T"; return 1; }
  assert_eq "$(_todo_res "$c")" '{"by":"ana","via":"shell","answer":"done","outcome":"done","task":null,"reason":null,"text":null}' || { rm -rf "$T"; return 1; }
  mail="$(cmd_inbox read --for alpha-orch --workspace alpha --all 2>/dev/null)"
  assert_contains "$mail" 'TO-DO "Add the production payments key": made a task: Paste the key into the secrets store' || { echo "$mail"; rm -rf "$T"; return 1; }
  assert_contains "$mail" 'TO-DO "Sign the hosting terms": not for me: the lead signs those - ask sam' || { rm -rf "$T"; return 1; }
  assert_contains "$mail" 'TO-DO "Top up the credit": done' || { rm -rf "$T"; return 1; }
  # a task named by the owner keeps his name
  local d; d="$(_todo_as alpha-orch alpha --title "Renew the domain" --happened "$TODO_HAPPENED")"
  cmd_decide answer "$d" task --name "Renew example.invalid" --by ana >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  assert_eq "$(_todo_res "$d" | jq -r .task.name)" "Renew example.invalid" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ONLY A PERSON ANSWERS A TO-DO (F27): no agent marks one done - not a
# builder, not core (who relays his word on a question, never on his own
# doing), not an orphan that shed its role, not a piped process.
test_only_a_person_answers_a_todo_never_an_agent() {
  _decide_fixture
  local id out role
  id="$(_todo_as alpha-orch alpha --title "Top up the credit" --happened "$TODO_HAPPENED")"
  for role in solo core lead member; do
    out="$(CEL_ROLE=$role cmd_decide answer "$id" done 2>&1)" && { echo "$role marked a to-do done"; rm -rf "$T"; return 1; }
    assert_contains "$out" "an agent does not answer an owner to-do" || { echo "$role: $out"; rm -rf "$T"; return 1; }
    ( CEL_ROLE=$role cmd_decide answer "$id" task >/dev/null 2>&1 ) && { echo "$role made it a task"; rm -rf "$T"; return 1; }
    ( CEL_ROLE=$role cmd_decide drop "$id" --why done >/dev/null 2>&1 ) && { echo "$role dropped a to-do"; rm -rf "$T"; return 1; }
  done
  out="$( export CEL_INBOX_ME=alpha-orch; cmd_decide answer "$id" done 2>&1)" && { echo "answered carrying CEL_INBOX_ME"; rm -rf "$T"; return 1; }
  assert_contains "$out" "carries CEL_INBOX_ME=alpha-orch but no agent role" || { rm -rf "$T"; return 1; }
  out="$(CEL_DECIDE_TTY=0 cmd_decide answer "$id" done --by ana 2>&1)" && { echo "answered with no terminal"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no terminal on stdin" || { rm -rf "$T"; return 1; }
  setsid env -u CEL_ROLE CEL_PRODUCT=alpha "$CEL_ROOT/bin/cel" decide answer "$id" done </dev/null >"$T/orphan.out" 2>&1 \
    && { echo "a detached orphan marked it done"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")')" "" || { rm -rf "$T"; return 1; }
  # its asker still withdraws its own
  CEL_ROLE=solo CEL_INBOX_ME=alpha-orch cmd_decide withdraw "$id" --why "topped up by the card" >/dev/null 2>&1 || { echo "the asker could not withdraw"; rm -rf "$T"; return 1; }
  # and a person at a terminal answers
  id="$(_todo_as alpha-orch alpha --title "Top up again" --happened "$TODO_HAPPENED")"
  cmd_decide answer "$id" done --by ana >/dev/null 2>&1 || { echo "a person was refused"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- b109 PR 2: defer, take the recommendation, several at once --------------
# A repo the card's workspace declares, so `landed:widget#7` can be checked.
_defer_fixture() {
  _decide_fixture
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:o/widget.git\n' > "$T/alpha/workspace.yaml"
  _PR_STATE=open
  _decide_pr_state() { # the forge, as a test says it is
    case "$_PR_STATE" in unreadable) return 1 ;; *) printf '%s' "$_PR_STATE" ;; esac
  }
  # when the suite's own steward looks: an hour from now unless a test says
  export CEL_DECIDE_NOW="$(date +%s)"
}
_mail_for() { # <asker> -> what it was sent, one per line
  cmd_inbox read --for "$1" --workspace alpha --all 2>/dev/null
}
_aged() { # <id> <days> - the card was first asked <days> ago
  local f="$CEL_INBOX_DIR/alpha.jsonl" ts; ts="$(date -d "-$2 days" -Is)"
  jq -c --arg id "$1" --arg ts "$ts" 'if .id == $id and .kind == "decision" then .ts = $ts else . end' "$f" > "$f.new" && mv "$f.new" "$f"
}
# A mixed box: bundle's first card is filed while it is on files, bundle is then switched to the store, and
# alpha stays on files. `cel decide list` shows every open card once, and in the order they were asked.
test_decide_list_on_a_mixed_box_shows_each_card_once_and_in_order() {
  _decide_fixture
  local a b c ids
  a="$(_ask_as alpha-orch alpha --title "alpha on files" --option "x::1")"
  b="$(_ask_as bundle-orch bundle --title "bundle before the switch" --option "b::y")"
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store switch bundle >/dev/null || { rm -rf "$T"; return 1; }
  c="$(_ask_as bundle-orch bundle --title "bundle after the switch" --option "b::y")"
  ids="$(cmd_decide list --json 2>/dev/null | jq -r '.id')"
  for id in "$a" "$b" "$c"; do
    assert_eq "$(grep -c "^$id\$" <<<"$ids")" 1 || { echo "card $id: $ids"; rm -rf "$T"; return 1; }
  done
  assert_eq "$(wc -l <<<"$ids" | tr -d ' ')" 3 || { echo "$ids"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r '.ts' | sort -c && echo ordered)" "ordered" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# What the owner answers reaches an asker whose workspace is switched: the card was filed on files, the answer goes to the
# store, and it wakes the asker's waiter. A second card is asked, answered and told there from end to end.
test_an_answer_to_a_card_of_a_switched_workspace_reaches_the_asker_and_wakes_it() {
  _decide_fixture
  rt_mail_on_files bundle || { rm -rf "$T"; return 1; }
  local id how out w i sealed
  for how in before after; do
    [ "$how" = after ] || id="$(_ask_as bundle-orch bundle --title "asked $how" --option "ship::now" --option "wait::a day")"
    [ "$how" = after ] || CEL_ROLE=core "$CEL_ROOT/bin/cel" store switch bundle >/dev/null || { rm -rf "$T"; return 1; }
    [ "$how" = after ] || sealed="$(stat -c '%s %y %i %a' "$CEL_INBOX_DIR/bundle.jsonl")"
    [ "$how" = before ] || id="$(_ask_as bundle-orch bundle --title "asked $how" --option "ship::now" --option "wait::a day")"
    cmd_inbox read --for bundle-orch --workspace bundle >/dev/null 2>&1
    "$CEL_ROOT/bin/cel" inbox wait --for bundle-orch --workspace bundle --parent $$ > "$T/woken" 2>&1 & w=$!
    for i in $(seq 1 100); do
      "$CEL_ROOT/bin/cel" inbox wait --for bundle-orch --workspace bundle --check >/dev/null 2>&1 && break; sleep 0.1
    done
    kill -0 "$w" 2>/dev/null || { echo "$how: the waiter had ended: $(cat "$T/woken")"; rm -rf "$T"; return 1; }
    cmd_decide answer "$id" 1 --by ana >/dev/null 2>&1 || { echo "$how: the answer was refused"; kill "$w"; rm -rf "$T"; return 1; }
    for i in $(seq 1 100); do kill -0 "$w" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$w" 2>/dev/null; then echo "$how: nobody was woken"; kill "$w"; rm -rf "$T"; return 1; fi
    wait "$w" || { echo "$how: the waiter failed: $(cat "$T/woken")"; rm -rf "$T"; return 1; }
    out="$(cmd_inbox read --for bundle-orch --workspace bundle 2>/dev/null)"
    assert_contains "$out" "ANSWER to \"asked $how\": ship" || { rm -rf "$T"; return 1; }
    assert_eq "$(_listed)" "" || { rm -rf "$T"; return 1; }
    assert_eq "$(rt_mail_filed bundle | jq -r --arg id "$id" 'select(.kind == "resolution" and .ref == $id) | .by')" ana || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(stat -c '%s %y %i %a' "$CEL_INBOX_DIR/bundle.jsonl")" "$sealed" || { echo "the sealed file was written"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
_listed() { cmd_decide list --json "$@" 2>/dev/null | jq -r '.id' | tr '\n' ' '; }

test_defer_takes_a_card_out_of_the_queue_and_the_tick_brings_it_back_and_the_asker_is_told() {
  _defer_fixture
  local id keep; id="$(_ask_as alpha-orch alpha --title "pick a style" --option "a::x" --option "b::y" --recommend 2)"
  keep="$(_ask_as alpha-orch alpha --title "other" --option "a::x")"
  cmd_decide defer "$id" --until later --why "after lunch" >/dev/null 2>&1 || { echo "defer refused"; rm -rf "$T"; return 1; }
  assert_eq "$(_listed)" "$keep " || { rm -rf "$T"; return 1; }
  assert_eq "$(_listed --deferred)" "$id " || { rm -rf "$T"; return 1; }
  local j; j="$(cmd_decide list --json --deferred 2>/dev/null)"
  assert_eq "$(jq -r .deferred <<< "$j")" true
  assert_eq "$(jq -r .deferred_kind <<< "$j")" time
  assert_eq "$(jq -r '.deferred_until_epoch - (env.CEL_DECIDE_NOW | tonumber)' <<< "$j")" 10800 || { rm -rf "$T"; return 1; }
  assert_contains "$(cmd_decide list --deferred 2>/dev/null)" "deferred until" || { rm -rf "$T"; return 1; }
  assert_contains "$(cmd_decide list --deferred 2>/dev/null)" "after lunch" || { rm -rf "$T"; return 1; }
  # the asker is told, naming the card, its id and when
  local m; m="$(_mail_for alpha-orch)"
  assert_contains "$m" "DEFERRED \"pick a style\" (decision $id)" || { echo "$m"; rm -rf "$T"; return 1; }
  # a tick before the time changes nothing
  cmd_decide return-due >/dev/null 2>&1
  assert_eq "$(_listed)" "$keep " || { rm -rf "$T"; return 1; }
  # the tick after it brings it back, once, and says so
  CEL_DECIDE_NOW=$((CEL_DECIDE_NOW + 10801)) cmd_decide return-due >/dev/null 2>&1
  CEL_DECIDE_NOW=$((CEL_DECIDE_NOW + 10802)) cmd_decide return-due >/dev/null 2>&1
  assert_eq "$(_listed | tr ' ' '\n' | sort | tr '\n' ' ')" "$(printf '%s\n' "$id" "$keep" | sort | tr '\n' ' ')" || { rm -rf "$T"; return 1; }
  assert_eq "$(_listed --deferred)" ""
  assert_eq "$(_mail_for alpha-orch | grep -c "BACK \"pick a style\" (decision $id)" || true)" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "return") | .ref' | wc -l | tr -d ' ')" 1
  rm -rf "$T"
}

# A person brings a deferred card back early: back in the queue now, its asker
# told who did it; a card in the queue is refused, and a second return finds nothing.
test_return_brings_a_deferred_card_back_now_and_says_who() {
  _defer_fixture
  local id keep; id="$(_ask_as alpha-orch alpha --title "pick a style" --option "a::x")"
  keep="$(_ask_as alpha-orch alpha --title "other" --option "a::x")"
  cmd_decide defer "$id" --until next-week >/dev/null 2>&1 || { echo "defer refused"; rm -rf "$T"; return 1; }
  local out; out="$(cmd_decide return "$keep" 2>&1)" && { echo "a card in the queue was returned: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "is not deferred" || { rm -rf "$T"; return 1; }
  cmd_decide return "$id" --why "the release moved up" >/dev/null 2>&1 || { echo "return refused"; rm -rf "$T"; return 1; }
  assert_eq "$(_listed --deferred)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(_listed | tr ' ' '\n' | sort | tr '\n' ' ')" "$(printf '%s\n' "$id" "$keep" | sort | tr '\n' ' ')" || { rm -rf "$T"; return 1; }
  assert_contains "$(_mail_for alpha-orch)" "BACK \"pick a style\" (decision $id): it is back in the owner's queue as a new card - brought back by" || { rm -rf "$T"; return 1; }
  assert_contains "$(_mail_for alpha-orch)" "the release moved up" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "return") | .by != "steward"')" true || { rm -rf "$T"; return 1; }
  ( cmd_decide return "$id" ) >/dev/null 2>&1 && { echo "returned twice"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_defer_times_tomorrow_next_week_and_an_exact_time_and_what_it_refuses() {
  _defer_fixture
  local id j; id="$(_ask_as alpha-orch alpha --title "t" --option "a::x")"
  cmd_decide defer "$id" --until tomorrow >/dev/null 2>&1
  j="$(cmd_decide list --json --deferred 2>/dev/null)"
  assert_eq "$(date -d "@$(jq -r .deferred_until_epoch <<< "$j")" '+%F %H:%M')" "$(date -d tomorrow +%F) 09:00" || { rm -rf "$T"; return 1; }
  cmd_decide defer "$id" --until next-week >/dev/null 2>&1
  j="$(cmd_decide list --json --deferred 2>/dev/null)"
  assert_eq "$(date -d "@$(jq -r .deferred_until_epoch <<< "$j")" '+%u %H:%M')" "1 09:00" || { rm -rf "$T"; return 1; }
  [ "$(jq -r .deferred_until_epoch <<< "$j")" -gt "$CEL_DECIDE_NOW" ] && [ "$(jq -r .deferred_until_epoch <<< "$j")" -le $((CEL_DECIDE_NOW + 8 * 86400)) ] || { echo "next-week is not within the next 8 days"; rm -rf "$T"; return 1; }
  local when; when="$(date -d '+2 days' '+%Y-%m-%dT14:30')"
  cmd_decide defer "$id" --until "$when" >/dev/null 2>&1
  j="$(cmd_decide list --json --deferred 2>/dev/null)"
  assert_eq "$(date -d "@$(jq -r .deferred_until_epoch <<< "$j")" '+%Y-%m-%dT%H:%M')" "$when" || { rm -rf "$T"; return 1; }
  # deferring again moved it; still one card
  assert_eq "$(cmd_decide list --json --deferred 2>/dev/null | wc -l | tr -d ' ')" 1
  local out
  out="$(cmd_decide defer "$id" --until "2020-01-01T09:00" 2>&1)" && { echo "a past time was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "in the past" || { rm -rf "$T"; return 1; }
  out="$(cmd_decide defer "$id" --until whenever 2>&1)" && { echo "junk was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "not a time or an event" || { rm -rf "$T"; return 1; }
  out="$(cmd_decide defer "$id" 2>&1)" && { echo "no --until was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "usage: cel decide defer" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_defer_until_a_pr_lands_is_checked_at_defer_time_and_by_the_tick() {
  _defer_fixture
  local id out; id="$(_ask_as alpha-orch alpha --title "wait for the PR" --option "a::x")"
  # refused at defer time, never accepted and then ignored
  out="$(cmd_decide defer "$id" --until "landed:nosuch#7" 2>&1)" && { echo "an undeclared repo was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "not a repo declared in workspace alpha" || { echo "$out"; rm -rf "$T"; return 1; }
  out="$(cmd_decide defer "$id" --until "landed:widget#x" 2>&1)" && { echo "a bad number was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "landed:<repo>#<number>" || { rm -rf "$T"; return 1; }
  _PR_STATE=unreadable
  out="$(cmd_decide defer "$id" --until "landed:widget#7" 2>&1)" && { echo "an unreadable PR was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cannot be read from its forge" || { rm -rf "$T"; return 1; }
  _PR_STATE=merged
  out="$(cmd_decide defer "$id" --until "landed:widget#7" 2>&1)" && { echo "a landed PR was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "has already landed" || { rm -rf "$T"; return 1; }
  _PR_STATE=closed
  out="$(cmd_decide defer "$id" --until "landed:widget#7" 2>&1)" && { echo "a closed PR was accepted"; rm -rf "$T"; return 1; }
  assert_contains "$out" "closed without landing" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "defer")')" "" || { rm -rf "$T"; return 1; }
  # accepted while it is open; the record says what it waits for
  _PR_STATE=open
  cmd_decide defer "$id" --until "landed:widget#7" >/dev/null 2>&1 || { echo "refused an open PR"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json --deferred 2>/dev/null | jq -r '.deferred_until + " " + .deferred_back')" "landed:widget#7 when widget#7 lands" || { rm -rf "$T"; return 1; }
  assert_contains "$(_mail_for alpha-orch)" "until when widget#7 lands" || { rm -rf "$T"; return 1; }
  # still open, or the forge says nothing: it stays put
  cmd_decide return-due >/dev/null 2>&1; _PR_STATE=unreadable; cmd_decide return-due >/dev/null 2>&1
  assert_eq "$(_listed)" "" || { rm -rf "$T"; return 1; }
  # landed: back, and the asker is told why
  _PR_STATE=merged
  cmd_decide return-due >/dev/null 2>&1
  assert_eq "$(_listed)" "$id " || { rm -rf "$T"; return 1; }
  assert_contains "$(_mail_for alpha-orch)" "widget#7 landed" || { rm -rf "$T"; return 1; }
  # a PR closed without landing brings it back too, saying so
  cmd_decide defer "$id" --until "later" >/dev/null 2>&1; _PR_STATE=open
  cmd_decide defer "$id" --until "landed:widget#8" >/dev/null 2>&1
  _PR_STATE=closed; cmd_decide return-due >/dev/null 2>&1
  assert_eq "$(_listed)" "$id " || { rm -rf "$T"; return 1; }
  assert_contains "$(_mail_for alpha-orch)" "widget#8 was closed without landing" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE LEAD'S RULING: after a return the card is new to the owner. Its age runs
# from the return; when it was first asked is kept beside it and in ts.
test_a_card_that_came_back_is_new_in_the_queue_and_keeps_when_it_was_first_asked() {
  rt_mail_cannot_switch "ages a card by rewriting the mailbox file (_aged)" && return 0
  _defer_fixture
  local old new j; old="$(_ask_as alpha-orch alpha --title "ancient" --option "a::x")"
  _aged "$old" 69
  new="$(_ask_as alpha-orch alpha --title "yesterday" --option "a::x")"
  _aged "$new" 1
  local ts0; ts0="$(cmd_decide list --json 2>/dev/null | jq -r --arg id "$old" 'select(.id == $id) | .ts')"
  assert_eq "$(_listed)" "$old $new " || { echo "before: $(_listed)"; rm -rf "$T"; return 1; }
  cmd_decide defer "$old" --until later >/dev/null 2>&1
  CEL_DECIDE_NOW=$((CEL_DECIDE_NOW + 10801)) cmd_decide return-due >/dev/null 2>&1
  # ordered from its return: after the card asked a day ago
  assert_eq "$(_listed)" "$new $old " || { echo "after: $(_listed)"; rm -rf "$T"; return 1; }
  j="$(cmd_decide list --json 2>/dev/null | jq -c --arg id "$old" 'select(.id == $id)')"
  [ "$(jq -r .age_secs <<< "$j")" -lt 120 ] || { echo "age runs from the return: $j"; rm -rf "$T"; return 1; }
  [ "$(jq -r .idle_secs <<< "$j")" -lt 120 ] || { echo "idle runs from the return: $j"; rm -rf "$T"; return 1; }
  [ "$(jq -r .asked_secs <<< "$j")" -gt $((68 * 86400)) ] || { echo "asked_secs keeps the first ask: $j"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .ts <<< "$j")" "$ts0" || { rm -rf "$T"; return 1; }
  [ -n "$(jq -r '.returned // empty' <<< "$j")" ] || { echo "no returned: $j"; rm -rf "$T"; return 1; }
  # in words: new age, first asked beside it
  assert_contains "$(cmd_decide list 2>/dev/null | grep "ancient")" "0m (back; first asked 69d ago)" || { cmd_decide list; rm -rf "$T"; return 1; }
  assert_contains "$(cmd_decide list 2>/dev/null | grep "yesterday")" " 1d: yesterday" || { rm -rf "$T"; return 1; }
  # a card that never left shows no such note, and is not nagged as stale at once
  case "$(cmd_decide list 2>/dev/null | grep yesterday)" in *back*) echo "an unreturned card says back"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}

test_a_deferred_card_can_still_be_answered_dropped_and_withdrawn_and_a_reask_keeps_it_deferred() {
  _defer_fixture
  local a b c; a="$(_ask_as alpha-orch alpha --title "A" --option "x::1" --option "y::2")"
  b="$(_ask_as alpha-orch alpha --title "B" --option "x::1")"
  c="$(_ask_as alpha-orch alpha --title "C" --option "x::1")"
  cmd_decide defer "$a" "$b" "$c" --until tomorrow >/dev/null 2>&1
  cmd_decide answer "$a" 2 --by ana >/dev/null 2>&1 || { echo "answer refused"; rm -rf "$T"; return 1; }
  cmd_decide drop "$b" --why "moot" --by ana >/dev/null 2>&1 || { echo "drop refused"; rm -rf "$T"; return 1; }
  CEL_ROLE=solo CEL_INBOX_ME=alpha-orch cmd_decide withdraw "$c" --why "settled" >/dev/null 2>&1 || { echo "withdraw refused"; rm -rf "$T"; return 1; }
  assert_eq "$(_listed --deferred)" "" || { rm -rf "$T"; return 1; }
  # a tick finds nothing to return for answered cards
  CEL_DECIDE_NOW=$((CEL_DECIDE_NOW + 3 * 86400)) cmd_decide return-due >/dev/null 2>&1
  assert_eq "$(_listed)" "" || { rm -rf "$T"; return 1; }
  # the asker's same-title re-ask updates the deferred card in place: it stays deferred
  local d; d="$(_ask_as alpha-orch alpha --title "D" --option "x::1")"
  cmd_decide defer "$d" --until tomorrow >/dev/null 2>&1
  local d2; d2="$(_ask_as alpha-orch alpha --title "D" --option "x::1" --option "z::new")"
  assert_eq "$d2" "$d" || { echo "the re-ask filed a second card"; rm -rf "$T"; return 1; }
  assert_eq "$(_listed)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json --deferred 2>/dev/null | jq -r '.options | length')" 2 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_only_a_person_defers_an_agent_never_does_not_even_for_its_own_card() {
  _defer_fixture
  local id out role; id="$(_ask_as alpha-orch alpha --title "mine" --option "x::1")"
  for role in solo lead member; do
    out="$(CEL_ROLE=$role CEL_INBOX_ME=alpha-orch cmd_decide defer "$id" --until later 2>&1)" && { echo "$role deferred"; rm -rf "$T"; return 1; }
  done
  out="$(CEL_ROLE=solo cmd_decide defer "$id" --until later 2>&1)" && { echo "an agent deferred its own card"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel decide defer: an agent does not answer an owner question" || { echo "$out"; rm -rf "$T"; return 1; }
  out="$(CEL_DECIDE_TTY=0 cmd_decide defer "$id" --until later 2>&1)" && { echo "deferred with no terminal"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no terminal on stdin" || { rm -rf "$T"; return 1; }
  out="$(CEL_INBOX_ME=alpha-orch cmd_decide defer "$id" --until later 2>&1)" && { echo "deferred carrying an agent's identity"; rm -rf "$T"; return 1; }
  assert_contains "$out" "carries CEL_INBOX_ME" || { rm -rf "$T"; return 1; }
  assert_eq "$(_listed)" "$id " || { rm -rf "$T"; return 1; }
  # a routed card: only its people or an owner
  _decide_people_fixture
  printf '_PR_STATE=open\n' >/dev/null
  id="$(_ask_as atlas-orch alpha --title "qa q" --topic qa --option "a::x")"
  _decide_me ann
  out="$(cmd_decide defer "$id" --until later 2>&1)" && { echo "a non-holder deferred a routed card"; rm -rf "$T"; return 1; }
  assert_contains "$out" "only they or an owner" || { rm -rf "$T"; return 1; }
  _decide_me jo
  cmd_decide defer "$id" --until later >/dev/null 2>&1 || { echo "the role holder was refused"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -r 'select(.kind == "defer") | .by')" jo || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_answer_recommended_takes_the_recommended_option_and_refuses_a_card_with_none() {
  _defer_fixture
  local id none out
  id="$(_ask_as alpha-orch alpha --title "pick" --option "flat::quick" --option "glossy::slow" --recommend 2)"
  none="$(_ask_as alpha-orch alpha --title "no view" --option "a::x" --option "b::y")"
  cmd_decide answer "$id" --recommended --by ana >/dev/null 2>&1 || { echo "refused"; rm -rf "$T"; return 1; }
  local r; r="$(rt_mail_filed alpha | jq -c --arg id "$id" 'select(.kind == "resolution" and .ref == $id)')"
  assert_eq "$(jq -r .answer <<< "$r")" glossy || { echo "$r"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .recommended <<< "$r")" true
  assert_eq "$(jq -r .by <<< "$r")" ana
  assert_eq "$(jq -r .via <<< "$r")" shell
  assert_contains "$(_mail_for alpha-orch)" 'ANSWER to "pick": glossy' || { rm -rf "$T"; return 1; }
  assert_contains "$(_mail_for alpha-orch)" "taking your recommendation" || { rm -rf "$T"; return 1; }
  out="$(cmd_decide answer "$none" --recommended --by ana 2>&1)" && { echo "answered a card with no recommendation"; rm -rf "$T"; return 1; }
  assert_contains "$out" "has no recommendation" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c --arg id "$none" 'select(.kind == "resolution" and .ref == $id)')" "" || { rm -rf "$T"; return 1; }
  # not with words or an option beside it; an agent is refused as for any answer
  out="$(cmd_decide answer "$none" 1 --recommended 2>&1)" && { echo "mixed --recommended with an option"; rm -rf "$T"; return 1; }
  id="$(_ask_as alpha-orch alpha --title "again" --option "a::x" --option "b::y" --recommend 1)"
  out="$(CEL_ROLE=solo cmd_decide answer "$id" --recommended 2>&1)" && { echo "an agent took the recommendation"; rm -rf "$T"; return 1; }
  assert_contains "$out" "an agent does not answer an owner question" || { rm -rf "$T"; return 1; }
  # a deferred card too
  cmd_decide defer "$id" --until later >/dev/null 2>&1
  cmd_decide answer "$id" --recommended --by ana >/dev/null 2>&1 || { echo "a deferred card was refused"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_several_cards_are_each_handled_on_their_own_and_reported_one_line_apiece() {
  _defer_fixture
  local a b c out rc ids
  a="$(_ask_as alpha-orch alpha --title "A" --option "x::1" --option "y::2" --recommend 2)"
  b="$(_ask_as alpha-orch alpha --title "B" --option "x::1" --option "y::2")"
  c="$(_ask_as alpha-orch alpha --title "C" --option "x::1" --option "y::2" --recommend 1)"
  # answer with the recommendation: B has none, the others go through
  rc=0; out="$(cmd_decide answer "$a" "$b" "$c" "999" --recommended --by ana 2>/dev/null)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 4 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$(grep "^$a" <<< "$out")" "$a: $a resolved" || assert_contains "$(grep "^$a" <<< "$out")" "resolved" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$(grep "^$b" <<< "$out")" "refused - cel decide answer: $b has no recommendation" || assert_contains "$(grep "^$b" <<< "$out")" "refused - $b has no recommendation" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$(grep "^999" <<< "$out")" "refused - no open owner decision with id 999" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(_listed)" "$b " || { echo "the others should be answered: $(_listed)"; rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -r --arg id "$c" 'select(.kind == "resolution" and .ref == $id) | .answer')" x || { rm -rf "$T"; return 1; }
  # defer several; one bad id; all good ones are deferred, exit 1
  local d e; d="$(_ask_as alpha-orch alpha --title "D" --option "x::1")"; e="$(_ask_as alpha-orch alpha --title "E" --option "x::1")"
  rc=0; out="$(cmd_decide defer "$d" "nope" "$e" --until tomorrow 2>/dev/null)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(_listed --deferred | tr ' ' '\n' | sort | tr '\n' ' ')" "$(printf '%s\n' "$d" "$e" | sort | tr '\n' ' ')" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "nope: refused - no open owner decision with id nope" || { echo "$out"; rm -rf "$T"; return 1; }
  # all good: exit 0
  rc=0; out="$(cmd_decide defer "$d" "$e" --until later 2>/dev/null)" || rc=$?
  assert_eq "$rc" 0 || { rm -rf "$T"; return 1; }
  # drop several
  rc=0; out="$(cmd_decide drop "$d" "$e" "$b" --why "tidy" --by ana 2>/dev/null)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 3 || { rm -rf "$T"; return 1; }
  assert_eq "$(_listed)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "resolution" and .dropped != null)' | wc -l | tr -d ' ')" 3
  # an agent is refused for every id and nothing is written
  ids="$(_ask_as alpha-orch alpha --title "F" --option "x::1")"
  local g; g="$(_ask_as alpha-orch alpha --title "G" --option "x::1")"
  rc=0; out="$(CEL_ROLE=solo cmd_decide drop "$ids" "$g" --why x 2>/dev/null)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "$ids: refused - " || { rm -rf "$T"; return 1; }
  assert_eq "$(_listed | tr ' ' '\n' | sort | tr '\n' ' ')" "$(printf '%s\n' "$ids" "$g" | sort | tr '\n' ' ')" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_several_cards_deferred_together_leave_each_the_lock_and_each_a_record() {
  _defer_fixture
  local i ids=()
  for i in 1 2 3 4; do ids+=("$(_ask_as alpha-orch alpha --title "card $i" --option "x::1")"); done
  cmd_decide defer "${ids[@]}" --until tomorrow >/dev/null 2>&1 &
  cmd_decide answer "${ids[0]}" 1 --by ana >/dev/null 2>&1
  wait
  # every card is closed or deferred, none lost and none twice
  assert_eq "$(rt_mail_filed alpha | jq -c 'select(.kind == "defer") | .ref' | sort -u | wc -l | tr -d ' ')" "$(rt_mail_filed alpha | jq -c 'select(.kind == "defer") | .ref' | wc -l | tr -d ' ')" || { rm -rf "$T"; return 1; }
  assert_eq "$(( $(_listed --deferred | wc -w) + $(rt_mail_filed alpha | jq -c 'select(.kind == "resolution")' | wc -l) ))" 4 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ONE MAILBOX THAT CANNOT BE READ HIDES NO OTHER, AND IS NEVER "NO SUCH DECISION": the list shows the rest, names the one
# and exits 1; a card in a mailbox that can be read is found and closed; an id that is not found is not said to be no
# decision, as it may be in the one that could not be read.
test_an_unreadable_mailbox_hides_no_other_and_is_not_no_decision() {
  _decide_fixture
  local id out rc=0
  id="$(_ask_as alpha-orch alpha --title "alpha's question" --option "a::x")"
  _ask_as bundle-orch bundle --title "bundle's question" --option "a::x" >/dev/null
  chmod 000 "$CEL_INBOX_DIR"/bundle.{jsonl,db} 2>/dev/null || true # its store too, when it is switched
  out="$(cmd_decide list --json 2>"$T/err")" || rc=$?
  assert_eq "$rc $(jq -r .id <<< "$out")" "1 $id" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/err")" "bundle: " || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/err")" "not every decision" || { rm -rf "$T"; return 1; }
  # one workspace is read alone
  rc=0; out="$(cmd_decide list --json --workspace alpha 2>"$T/err")" || rc=$?
  assert_eq "$rc $(jq -r .id <<< "$out") $(cat "$T/err")" "0 $id " || { rm -rf "$T"; return 1; }
  rc=0; out="$(cmd_decide list --workspace bundle 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$out" "bundle: " || { rm -rf "$T"; return 1; }
  case "$out" in *"no open owner decisions"*) echo "an unreadable mailbox read as no decisions: $out"; rm -rf "$T"; return 1 ;; esac
  # the bridge finds what is there, and fails on what it cannot tell
  assert_eq "$(. "$CEL_ROOT/lib/decide_bridge.sh"; _db_lookup "$id" 2>/dev/null | jq -r '[.ws, .open] | join(" ")')" "alpha true" || { rm -rf "$T"; return 1; }
  ( . "$CEL_ROOT/lib/decide_bridge.sh"; _db_lookup 123 >/dev/null 2>&1 ) && { echo "an id that may be in the unreadable mailbox was looked up as in none"; rm -rf "$T"; return 1; }
  rc=0; out="$( (cmd_decide drop 123 --why "moot") 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$out" "one could not be" || { rm -rf "$T"; return 1; }
  case "$out" in *"no open owner decision with id"*) echo "said to be no decision: $out"; rm -rf "$T"; return 1 ;; esac
  rc=0; cmd_decide return-due >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
  (cmd_decide drop "$id" --why "moot") >/dev/null 2>&1 || { echo "a card in a readable mailbox could not be dropped"; rm -rf "$T"; return 1; }
  assert_eq "$(cmd_decide list --json --workspace alpha 2>/dev/null)" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A FAILED READ OF WHAT IS OPEN FILES NOTHING. The runtime refuses the read and still takes an append (one older than the
# export's flags does just that): a question or a to-do asked again must not become a second open card. (A notice is the
# runtime's own: it reads and writes in one step.)
test_a_card_asked_again_is_not_filed_twice_when_the_open_cards_cannot_be_read() {
  _decide_fixture
  local before
  export CEL_INBOX_ME=alpha-orch
  _filing() {
    case "$1" in
      ask) cmd_decide ask --workspace alpha --title "Pick one" --option "a::x" --context "$DECIDE_CTX" ;;
      todo) cmd_decide todo --workspace alpha --title "Top up the gateway" --happened "The gateway account ran out of credit, and only the owner can top it up." --action "Add credit" ;;
    esac
  }
  (_filing ask && _filing todo) >/dev/null 2>&1 || { echo "the first cards were not filed"; rm -rf "$T"; return 1; }
  before="$(rt_mail_filed alpha)"
  (
    eval "$(declare -f cmd_inbox | sed '1s/^cmd_inbox /_real_cmd_inbox /')"
    cmd_inbox() { case "$1" in export|workspaces) echo "cel inbox $1: refused by an older runtime"; return 1 ;; esac; _real_cmd_inbox "$@"; }
    for c in ask todo; do
      rc=0; out="$( (_filing "$c") 2>&1)" || rc=$?
      [ "$rc" -ne 0 ] || { echo "$c said it was filed: $out"; exit 1; }
      assert_contains "$out" "nothing was filed" || exit 1
      assert_contains "$out" "refused by an older runtime" || exit 1
    done
    rc=0; out="$( (cmd_decide migrate) 2>&1)" || rc=$?
    assert_eq "$rc" 1 || exit 1
    assert_contains "$out" "nothing is migrated" || exit 1
    rc=0; out="$( (cmd_decide list --mine) 2>&1)" || rc=$?
    assert_eq "$rc" 1 || exit 1
    assert_contains "$out" "workspaces with mail cannot be read" || exit 1
  ) || { rm -rf "$T"; return 1; }
  assert_eq "$(rt_mail_filed alpha)" "$before" || { echo "a second card was filed"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE READERS TAKE THE MAILBOX FROM CEL, NOT FROM ITS FILE. The mailbox file is not in the
# folder at all: a stand-in `cmd_inbox` answers `workspaces` and `export` from a copy of it,
# and answers no `path`. A reader that still opened <ws>.jsonl would find nothing and answer
# nothing. A mailbox that cannot be exported is a failure of the reader, not an empty queue.
test_decide_readers_take_the_mailbox_from_export_not_its_file() {
  (
    set -o pipefail
    T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
    COPY="$T/copy"; mkdir -p "$COPY" "$T/inbox"
    export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"
    mkdir -p "$HOME"; : > "$CEL_REGISTRY"
    cmd_inbox() {
      local sub="$1" ws="" all=0 f; shift
      while [ $# -gt 0 ]; do
        case "$1" in --workspace) ws="$2"; shift ;; --all-workspaces) all=1 ;; esac
        shift
      done
      case "$sub" in
        workspaces) for f in "$COPY"/*.jsonl; do [ -e "$f" ] && basename "$f" .jsonl; done ;;
        export)
          if [ "$ws" = broken ]; then echo "cel inbox export: broken: Permission denied (os error 13)"; return 1; fi
          if [ "$all" = 1 ]; then
            for f in "$COPY"/*.jsonl; do [ -e "$f" ] && sed "s|^|[$(basename "$f" .jsonl)] |" "$f"; done
          elif [ -f "$COPY/$ws.jsonl" ]; then cat "$COPY/$ws.jsonl"; fi ;;
        *) return 1 ;;
      esac
    }
    printf '%s\n' '{"id":"500","ts":"2026-12-20T00:00:00+00:00","to":"owner","from":"alpha-orch","kind":"decision","title":"Pick one","fp":"decide:pick","asker":"alpha-orch","options":[{"label":"a","effect":"x","tradeoff":"y"}],"route":{}}' > "$COPY/alpha.jsonl"
    assert_eq "$(decide_all_json | jq -r '.id + " " + .workspace')" "500 alpha" || exit 1
    assert_eq "$(decide_open_json alpha | jq -r .id)" "500" || exit 1
    decide_open_json broken >/dev/null 2>&1 && { echo "a mailbox that cannot be exported read as no decisions"; exit 1; }
    exit 0
  )
}
