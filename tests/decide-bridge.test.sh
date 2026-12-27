# shellcheck shell=bash
# THE DECIDE BRIDGE (lib/decide_bridge.sh): every open owner decision mirrored
# into the owner's Focus Flow Inbox, and his answers recorded back. Focus Flow
# is tests/lib/fake_focus_flow.py on loopback; the mailboxes, registry, config
# and bridge state are this test's own.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/decide.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/fake-units.sh"
source "$CEL_ROOT/tests/lib/checkpoint-card.sh"

DECIDE_CTX="The widget build broke after the alpha merge and the beta release waits on it. Option one ships today with a known gap; option two waits a day. I recommend one; if nobody answers, beta slips."

_wait_file() { local i; for i in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }

# Two registered workspaces, a mailbox dir, the fake Focus Flow up and the
# bridge switched on the owner's way: its URL and token in the bridge's own
# folder. The fake speaks plain http, which only the suite's own override
# (CEL_DECIDE_BRIDGE_ALLOW_HTTP, honoured under tests/run.sh alone) allows.
_fb() {
  T="$(mktemp -d)"
  export HOME="$T/home" XDG_DATA_HOME="$T/data"; mkdir -p "$HOME" "$XDG_DATA_HOME"
  rt_fixture_install || return 1
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox"; mkdir -p "$CEL_INBOX_DIR"; rt_mail_switch "$CEL_INBOX_DIR" || return 1
  mkdir -p "$T/alpha" "$T/bundle"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  bundle: {path: "%s/bundle"}\n' "$T" "$T" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos:\n  - {name: widget, url: "ssh://git@github.com/someone/widget.git"}\n' > "$T/alpha/workspace.yaml"
  printf 'name: bundle\n' > "$T/bundle/workspace.yaml"
  FF="$T/ff"; mkdir -p "$FF"
  export FAKE_FF_TOKEN="ff-secret-$RANDOM$RANDOM$RANDOM"
  python3 "$CEL_ROOT/tests/lib/fake_focus_flow.py" "$FF" 2>"$T/ff.err" &
  FF_PID=$!
  _wait_file "$FF/port" || { echo "the fake Focus Flow did not start"; cat "$T/ff.err"; return 1; }
  BR="$XDG_DATA_HOME/cel/decide-bridge"
  mkdir -p "$BR" && chmod 700 "$BR"
  ( umask 077; printf '%s\n' "$FAKE_FF_TOKEN" > "$BR/token" )
  printf 'http://127.0.0.1:%s\n' "$(cat "$FF/port")" > "$BR/url"
  export CEL_DECIDE_BRIDGE_ALLOW_HTTP=1
  # the owner's Focus Flow answer records only inside the cel-decide-bridge
  # unit's own pass: here, systemd names this test's shell as its main
  # process (tests/lib/fake-units.sh)
  fake_units_install "$T/bin" "$T/units"; export PATH="$T/bin:$PATH"
  fake_unit "$T/units" cel-decide-bridge.service "$$"
}
_fb_done() { kill "$FF_PID" 2>/dev/null || true; wait "$FF_PID" 2>/dev/null || true; rm -rf "$T"; }
_ask_as() { # <asker> <ws> args...
  local who="$1" ws="$2"; shift 2
  CEL_INBOX_ME="$who" cmd_decide ask --workspace "$ws" --context "$DECIDE_CTX" "$@" 2>/dev/null
}
_tick() { ( cmd_decide bridge tick ) 2>>"$T/tick.err"; }
_reqs() { # <jq select> -> the matching requests, one per line
  [ -f "$FF/requests.log" ] || return 0
  jq -c "select($1)" "$FF/requests.log"
}
_count() { _reqs "$1" | grep -c . || true; }
_posts() { _count '.method == "POST"'; }
_posted_refs() { _reqs '.method == "POST"' | jq -r '.body.cards[].ref' | sort; }
_deletes_of() { _count ".method == \"DELETE\" and .path == \"/gateway/inbox/cards/celestial/$1\""; }
_ff_card() { jq -c --arg k "celestial/$1" '.[$k]' "$FF/cards.json"; }
_batch() { # <seq> <answers json array> - one closed batch of the owner's answers
  local cur='[]'; [ -f "$FF/batches.json" ] && cur="$(cat "$FF/batches.json")"
  jq -c --argjson s "$1" --argjson a "$2" '. + [{id: ("ab_" + ($s | tostring)), seq: $s, closed_at: "2026-12-05T10:00:00Z", answers: $a}]' \
    <<< "$cur" > "$FF/batches.json"
}
_ans() { # <ref> <answer> [option] [label] [text] [id] - every answer Focus Flow sends has an id (ia_...)
  jq -nc --arg r "$1" --arg a "$2" --arg o "${3:-}" --arg l "${4:-}" --arg t "${5:-}" --arg id "${6:-}" \
    '{source: "celestial", ref: $r, kind: "decision", answer: $a, option: $o, label: $l, text: $t,
      answered_at: "2026-12-05T09:59:00Z", by: "owner"} + (if $id != "" then {id: $id} else {} end)'
}
_resolutions() { # <ws> <id>
  rt_mail_filed "$1" | jq -c --arg id "$2" 'select(.kind == "resolution" and .ref == $id)'
}
_mail_for() { # <ws> <alias>
  cmd_inbox read --for "$2" --workspace "$1" --all 2>/dev/null
}

test_bridge_posts_each_open_card_once_and_reposts_only_a_changed_one() {
  _fb || { _fb_done; return 1; }
  local a b
  a="$(_ask_as alpha-orch alpha --title "pick a style" --option "flat::quick, plain" --option "glossy::slower, prettier" \
    --recommend 2 --blocks "the landing page" --urgent --pr widget#7)"
  b="$(_ask_as bundle-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_posts)" 1 || { _fb_done; return 1; }
  assert_eq "$(_posted_refs | tr '\n' ' ')" "$(printf '%s\n' "$a" "$b" | sort | tr '\n' ' ')" || { _fb_done; return 1; }
  local c; c="$(_reqs '.method == "POST"' | jq -c --arg r "$a" '.body.cards[] | select(.ref == $r)')"
  assert_eq "$(jq -r '[.source, .kind, .title, .recommended, .blocks, .asker, .urgent, .allow_text, .link] | join("|")' <<< "$c")" \
    "celestial|decision|pick a style|2|the landing page|alpha-orch|true|true|https://github.com/someone/widget/pull/7" || { _fb_done; return 1; }
  assert_eq "$(jq -c '.options' <<< "$c")" '[{"id":"1","label":"flat","detail":"quick, plain"},{"id":"2","label":"glossy","detail":"slower, prettier"}]' || { _fb_done; return 1; }
  assert_eq "$(jq -r .summary <<< "$c")" "$DECIDE_CTX" || { _fb_done; return 1; }
  # the token travelled as the bearer only
  assert_eq "$(_ff_card "$b" | jq -r .status)" open || { _fb_done; return 1; }
  # nothing changed: nothing posted
  _tick || { _fb_done; return 1; }
  assert_eq "$(_posts)" 1 || { echo "an unchanged card was posted again"; _fb_done; return 1; }
  # the asker re-asks one: only that one goes again
  _ask_as alpha-orch alpha --title "pick a style" --option "flat::quick, plain" --option "glossy::slower, prettier" \
    --option "matte::in between" --recommend 3 --pr widget#7 >/dev/null
  _tick || { _fb_done; return 1; }
  assert_eq "$(_posts)" 2 || { _fb_done; return 1; }
  assert_eq "$(_reqs '.method == "POST"' | tail -1 | jq -r '[.body.cards[].ref] | join(" ")')" "$a" || { _fb_done; return 1; }
  assert_eq "$(_ff_card "$a" | jq -r '.options | length')" 3 || { _fb_done; return 1; }
  _fb_done
}

# A Focus Flow card has no fields of its own for what happened, the choice or
# what happens if ignored: they make its summary, in that order (what happened
# in place of the context). Each option's effect is its detail, its tradeoff
# after it. A changed effect is a changed card.
test_bridge_carries_the_card_fields_in_summary_and_option_detail() {
  _fb || { _fb_done; return 1; }
  local a; a="$(_ask_as alpha-orch alpha --title "rename column" --option "split it::two PRs" --option "merge as is" \
    --happened "The rename landed in one migration." --choice "Merge it as it is, or split it?" \
    --effect "1::Implement runs again." --effect "2::Lands now; the report fails." \
    --if-ignored "Nothing merges." --group-key rename)"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  local c; c="$(_reqs '.method == "POST"' | jq -c --arg r "$a" '.body.cards[] | select(.ref == $r)')"
  assert_eq "$(jq -r .summary <<< "$c")" "$(printf 'The rename landed in one migration.\n\nThe choice: Merge it as it is, or split it?\n\nIf ignored: Nothing merges.')" \
    || { echo "$c"; _fb_done; return 1; }
  assert_eq "$(jq -c '.options' <<< "$c")" \
    '[{"id":"1","label":"split it","detail":"Implement runs again. - two PRs"},{"id":"2","label":"merge as is","detail":"Lands now; the report fails."}]' \
    || { _fb_done; return 1; }
  assert_eq "$(jq -r .title <<< "$c")" "rename column" || { _fb_done; return 1; }
  _ask_as alpha-orch alpha --title "rename column" --option "split it::two PRs" --option "merge as is" \
    --happened "The rename landed in one migration." --choice "Merge it as it is, or split it?" \
    --effect "1::Implement runs again." --effect "2::Lands now; two reports fail." \
    --if-ignored "Nothing merges." --group-key rename >/dev/null
  _tick || { _fb_done; return 1; }
  assert_eq "$(_posts)" 2 || { echo "a changed effect was not posted again"; _fb_done; return 1; }
  assert_eq "$(_ff_card "$a" | jq -r '.options[1].detail')" "Lands now; two reports fail." || { _fb_done; return 1; }
  _fb_done
}

# A RISK-CHECKPOINT QUESTION REACHES FOCUS FLOW WHOLE: a PR's question
# (tools/checkpoint/labels.py ask) is mirrored with every line break of what
# happened - the lead, what the PR did, each signal a "- " row, which Focus
# Flow's markdown shows as a list - then the choice and what happens if ignored.
# Nothing is cut: the card fits the 2,000 characters Focus Flow shows.
_fb_checkpoint_card() { # <labels.py ask fields> -> the card Focus Flow was sent for it
  local id
  id="$(_decide_locked alpha _decide_ask_write alpha checkpoint "$(jq -r .title <<<"$1")" "$(jq -c '
    {title, options, recommended, context, blocks: "", asker: "checkpoint", message: .title, prs: [], topic: "owner",
     happened, choice, if_ignored, group_key}' <<<"$1")" 2>/dev/null)"
  _tick || { cat "$T/tick.err" >&2; return 1; }
  _reqs '.method == "POST"' | jq -c --arg r "$id" '.body.cards[] | select(.ref == $r)'
}
test_bridge_mirrors_a_checkpoint_card_whole_with_its_line_breaks() {
  _fb || { _fb_done; return 1; }
  local card c
  card="$(_ck_ask_input | python3 "$CEL_ROOT/tools/checkpoint/labels.py" ask)" || { _fb_done; return 1; }
  c="$(_fb_checkpoint_card "$card")" || { _fb_done; return 1; }
  assert_eq "$(jq -r .summary <<<"$c")" \
    "$(jq -r '.happened + "\n\nThe choice: " + .choice + "\n\nIf ignored: " + .if_ignored' <<<"$card")" || { echo "$c"; _fb_done; return 1; }
  assert_eq "$(jq -r '.summary | split("\n") | map(select(startswith("- "))) | length' <<<"$c")" 2 || { _fb_done; return 1; }
  assert_eq "$(jq -r '.summary | split("\n\n") | length' <<<"$c")" 8 || { _fb_done; return 1; }
  assert_eq "$(jq -r '"\(.title) | \([.options[].label] | join(", ")) | \(.recommended)"' <<<"$c")" \
    "Risk check: widget#406 at c0ffee406d00 | widget#406: Land - it was fine, widget#406: Ask - a person should look first, widget#406: Block - it should not have merged, widget#406: Skip this PR | null" \
    || { _fb_done; return 1; }
  _fb_done
}

# A PR'S TITLE REACHES FOCUS FLOW AS PLAIN WORDS. Focus Flow draws a card's
# summary as markdown, and a PR's title is written by whoever opened the PR:
# one carrying a link, a mention, an escape sequence, code ticks, a
# right-to-left override, an image tag, emphasis or a zero-width space is
# mirrored with none of them - its words only.
test_bridge_mirrors_a_hostile_pr_title_as_plain_words() {
  _fb || { _fb_done; return 1; }
  local card c
  card="$(_ck_ask_input 406 "$(_ck_hostile_title)" | python3 "$CEL_ROOT/tools/checkpoint/labels.py" ask)" || { _fb_done; return 1; }
  c="$(_fb_checkpoint_card "$card")" || { _fb_done; return 1; }
  # The summary's first line is the PR's own link (its address has "://"); the title and the rest must show no markup.
  _ck_no_markup "$(jq -r '[.title, (.summary | split("\n") | .[1:] | join("\n")), (.options[] | .label, (.detail // ""))] | join("\n")' <<<"$c")" "the Focus Flow card" \
    || { _fb_done; return 1; }
  assert_contains "$(jq -r .summary <<<"$c")" 'widget#406 "click me evil.example/x everyone' || { echo "$c"; _fb_done; return 1; }
  _fb_done
}

# A workspace moves to the mail store and back again: each card reaches Focus Flow once whichever side it was filed on,
# none is sent or withdrawn again by the move, and an answer from there reaches the asker on either side.
test_bridge_sends_nothing_twice_across_a_switch_and_a_switch_back() {
  _fb && rt_mail_on_files bundle || { _fb_done; return 1; }
  local a b c want step
  _once() { # <step> <refs...>: every card so far posted once, none withdrawn, over two passes
    step="$1"; shift
    _tick && _tick || { echo "$step"; cat "$T/tick.err"; return 1; }
    want="$(printf '%s\n' "$@" | sort)"
    assert_eq "$(_posted_refs)" "$want" || { echo "posted, $step"; return 1; }
    assert_eq "$(_count '.method == "DELETE"')" 0 || { echo "withdrawn, $step"; return 1; }
  }
  _answered() { # <step> <card> <answer>: recorded once as the owner's, and mailed to the asker once
    assert_eq "$(_resolutions bundle "$2" | jq -r '[.by, .via, .answer] | join("|")')" "owner|focus_flow|$3" || { echo "$1"; return 1; }
    assert_eq "$(_mail_for bundle gadget-orch | grep -c "ANSWER to \"$1\"")" 1 || { echo "mail, $1"; return 1; }
  }
  a="$(_ask_as gadget-orch bundle --title "asked on files" --option "yes::ship" --option "no::wait")"
  _once "on files" "$a" || { _fb_done; return 1; }
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store switch bundle >/dev/null || { _fb_done; return 1; }
  _once "after the switch" "$a" || { _fb_done; return 1; }
  b="$(_ask_as gadget-orch bundle --title "asked in the store" --option "yes::ship" --option "no::wait")"
  _once "a card filed in the store" "$a" "$b" || { _fb_done; return 1; }
  _batch 1 "[$(_ans "$a" option 2 no "" ia_1)]"
  _once "an answer to the card from before" "$a" "$b" || { _fb_done; return 1; }
  _answered "asked on files" "$a" no || { _fb_done; return 1; }
  CEL_ROLE=core "$CEL_ROOT/bin/cel" store back bundle >/dev/null || { _fb_done; return 1; }
  _once "after the switch back" "$a" "$b" || { _fb_done; return 1; }
  _answered "asked on files" "$a" no || { echo "after the switch back"; _fb_done; return 1; }
  _batch 2 "[$(_ans "$b" option 1 yes "" ia_2)]"
  c="$(_ask_as gadget-orch bundle --title "asked on files again" --option "yes::ship" --option "no::wait")"
  _once "on files again" "$a" "$b" "$c" || { _fb_done; return 1; }
  _answered "asked in the store" "$b" yes || { _fb_done; return 1; }
  _fb_done
}

# More than one batch's worth goes out in batches of at most 50.
test_bridge_posts_in_batches_of_fifty() {
  _fb || { _fb_done; return 1; }
  local i
  for i in $(seq 1 60); do
    jq -nc --arg id "17911000000000$((10000 + i))" --arg t "question $i" \
      '{id: $id, ts: "2026-12-05T09:00:00+00:00", to: "owner", from: "bundle-orch", kind: "decision", asker: "bundle-orch",
        title: $t, message: $t, context: "c", blocks: "", options: [{label: "a", tradeoff: ""}, {label: "b", tradeoff: ""}]}'
  done | "$CEL_ROOT/bin/cel" inbox append --workspace bundle || { _fb_done; return 1; }
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_reqs '.method == "POST"' | jq -r '.body.cards | length' | tr '\n' ' ')" "50 10 " || { _fb_done; return 1; }
  _fb_done
}

# A question routed to someone other than the owner is theirs to answer: it
# never reaches his Inbox. Routed to him (an owner topic) or not routed at
# all, it does.
test_bridge_skips_cards_routed_to_another_person() {
  _fb || { _fb_done; return 1; }
  cat > "$T/alpha/workspace.yaml" <<'YML'
name: alpha
repos:
  - {name: atlas-web}
products:
  - name: atlas
    repos: [atlas-web]
people:
  - id: sam
    roles: [owner]
  - id: jo
    products: {atlas: [qa]}
YML
  printf 'me: sam\n' > "$T/alpha/workspace.local.yaml"
  local qa own free
  qa="$(_ask_as atlas-orch alpha --title "ship the qa build?" --topic qa --option "yes::now" --option "no::later")"
  own="$(_ask_as atlas-orch alpha --title "which launch date?" --option "monday::early" --option "friday::safe")"
  free="$(_ask_as bundle-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_posted_refs | tr '\n' ' ')" "$(printf '%s\n' "$own" "$free" | sort | tr '\n' ' ')" || { echo "qa=$qa"; _fb_done; return 1; }
  _fb_done
}

# A ROUTINE NOTICE (cel decide notice) is never a card: it asks nothing, and
# mirrored they would flood his Inbox. A notice can never take a question's
# card away: one under its title is refused and the card stays open.
test_bridge_skips_routine_notices_and_never_withdraws_a_question_for_one() {
  _fb || { _fb_done; return 1; }
  local q old n
  q="$(_ask_as alpha-orch alpha --title "PR #7 is in - tell the team?" --option "yes::now" --option "no::later")"
  old="$(_ask_as bundle-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  n="$(CEL_INBOX_ME=alpha-orch cmd_decide notice landed --workspace alpha --title "PR #8 landed" 2>/dev/null)"
  [ -n "$n" ] || { echo "the notice was not filed"; _fb_done; return 1; }
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_posted_refs | tr '\n' ' ')" "$(printf '%s\n' "$q" "$old" | sort | tr '\n' ' ')" || { echo "notice=$n"; _fb_done; return 1; }
  ( CEL_INBOX_ME=alpha-orch cmd_decide notice landed --workspace alpha --title "PR #7 is in - tell the team?" >/dev/null 2>&1 ) \
    && { echo "a notice replaced an open question"; _fb_done; return 1; }
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_deletes_of "$q")" 0 || { _fb_done; return 1; }
  assert_eq "$(_ff_card "$q" | jq -r .status)" open || { _fb_done; return 1; }
  assert_eq "$(_ff_card "$old" | jq -r .status)" open || { _fb_done; return 1; }
  assert_eq "$(_count ".method == \"POST\" and (.body.cards | any(.ref == \"$n\"))")" 0 || { _fb_done; return 1; }
  _fb_done
}

test_bridge_records_an_answer_as_the_owner_and_mails_the_asker() {
  _fb || { _fb_done; return 1; }
  local id; id="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  _batch 1 "[$(_ans "$id" option 2 no "" ia_1)]"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null)" "" || { _fb_done; return 1; }
  local r; r="$(_resolutions bundle "$id")"
  assert_eq "$(jq -r '[.by, .via, .answer, .answer_id] | join("|")' <<< "$r")" \
    "owner|focus_flow|no|ia_1" || { echo "$r"; _fb_done; return 1; }
  local mail; mail="$(_mail_for bundle gadget-orch)"
  assert_contains "$mail" 'ANSWER to "merge now?": no' || { echo "$mail"; _fb_done; return 1; }
  assert_contains "$mail" 'via Focus Flow' || { _fb_done; return 1; }
  # a free-text answer is an answer too
  local t; t="$(_ask_as gadget-orch bundle --title "colour?" --option "red::loud" --option "blue::calm")"
  _tick || { _fb_done; return 1; }
  _batch 2 "[$(_ans "$t" text "" "" "teal, like the logo")]"
  _tick || { _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$t" | jq -r .answer)" "teal, like the logo" || { _fb_done; return 1; }
  # an answer without an id is keyed by its batch, card and time
  assert_eq "$(_resolutions bundle "$t" | jq -r .answer_id)" "ab_2:$t:2026-12-05T09:59:00Z" || { _fb_done; return 1; }
  assert_contains "$(_mail_for bundle gadget-orch)" 'teal, like the logo' || { _fb_done; return 1; }
  assert_eq "$(cat "$BR/cursor")" 2 || { _fb_done; return 1; }
  _fb_done
}

# First answer wins: a Focus Flow answer for a question already closed here
# is dropped, and its card withdrawn.
test_bridge_drops_an_answer_for_a_closed_card_and_withdraws_it() {
  _fb || { _fb_done; return 1; }
  local id; id="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  _tick || { _fb_done; return 1; }
  CEL_DECIDE_TTY=1 cmd_decide answer "$id" 1 --by console >/dev/null 2>&1 || { _fb_done; return 1; }
  _batch 1 "[$(_ans "$id" option 2 no)]"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id" | grep -c .)" 1 || { _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id" | jq -r .answer)" yes || { _fb_done; return 1; }
  assert_eq "$(_deletes_of "$id")" 1 || { _fb_done; return 1; }
  assert_eq "$(_mail_for bundle gadget-orch | grep -c 'ANSWER to')" 1 || { _fb_done; return 1; }
  # and an answer for a question we never had is dropped the same way
  _batch 2 "[$(_ans 1791999999999999999 option 1 yes)]"
  _tick || { _fb_done; return 1; }
  assert_eq "$(cat "$BR/cursor")" 2 || { _fb_done; return 1; }
  _fb_done
}

# Answered on the CLI (or the dashboard), withdrawn by its asker, or
# superseded: gone from the Inbox on the next tick, and only once.
test_bridge_withdraws_cards_closed_on_our_side() {
  _fb || { _fb_done; return 1; }
  local a w s n
  a="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  w="$(_ask_as gadget-orch bundle --title "rename it?" --option "yes::now" --option "no::never")"
  s="$(_ask_as gadget-orch bundle --title "which host?" --option "a::cheap" --option "b::fast")"
  _tick || { _fb_done; return 1; }
  CEL_DECIDE_TTY=1 cmd_decide answer "$a" 1 --by console >/dev/null 2>&1 || { _fb_done; return 1; }
  CEL_INBOX_ME=gadget-orch cmd_decide withdraw "$w" --why "settled in chat" >/dev/null 2>&1 || { _fb_done; return 1; }
  n="$(_ask_as gadget-orch bundle --title "which host, now?" --option "a::cheap" --option "c::both" --supersedes "$s")"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  local id
  for id in "$a" "$w" "$s"; do
    assert_eq "$(_deletes_of "$id")" 1 || { echo "not withdrawn once: $id"; _fb_done; return 1; }
    assert_eq "$(_ff_card "$id" | jq -r .status)" withdrawn || { _fb_done; return 1; }
  done
  assert_eq "$(_ff_card "$n" | jq -r .status)" open || { _fb_done; return 1; }
  _tick || { _fb_done; return 1; }
  assert_eq "$(_count '.method == "DELETE"')" 3 || { echo "withdrawn again"; _fb_done; return 1; }
  _fb_done
}

# The owner took his answer back after we recorded it: nothing reopens
# silently. The asker and root are told, and the same question is filed
# again - so it is back in cel decide list and in his Inbox.
test_bridge_undone_answer_files_the_question_again() {
  _fb || { _fb_done; return 1; }
  local id; id="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait" --recommend 1 --urgent \
    --happened "CI went green." --choice "Merge now?" --effect "1::Lands now." --if-ignored "It waits." --group-key merges)"
  _tick || { _fb_done; return 1; }
  _batch 1 "[$(_ans "$id" option 1 yes "" ia_1)]"
  _tick || { _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id" | jq -r .via)" focus_flow || { _fb_done; return 1; }
  _batch 2 "[$(_ans "$id" undone "" "" "" ia_2)]"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  local open; open="$(cmd_decide list --json 2>/dev/null)"
  assert_eq "$(grep -c . <<< "$open")" 1 || { echo "$open"; _fb_done; return 1; }
  local n; n="$(jq -r .id <<< "$open")"
  [ "$n" != "$id" ] || { echo "the old question reopened in place"; _fb_done; return 1; }
  assert_eq "$(jq -r '[.title, .asker, .reasked_from, .recommended, .urgent, (.options | length), .happened, .choice, .if_ignored, .group_key, .options[0].effect] | join("|")' <<< "$open")" \
    "merge now?|gadget-orch|$id|1|true|2|CI went green.|Merge now?|It waits.|merges|Lands now." || { echo "$open"; _fb_done; return 1; }
  assert_contains "$(_mail_for bundle gadget-orch)" "took back" || { _fb_done; return 1; }
  assert_contains "$(_mail_for bundle root)" "took back" || { _fb_done; return 1; }
  # the old card is withdrawn, the new one posted
  assert_eq "$(_deletes_of "$id")" 1 || { _fb_done; return 1; }
  assert_eq "$(_ff_card "$n" | jq -r .status)" open || { _fb_done; return 1; }
  # the same batch again files nothing more
  printf '1\n' > "$BR/cursor"
  _tick || { _fb_done; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | grep -c .)" 1 || { _fb_done; return 1; }
  assert_eq "$(_mail_for bundle root | grep -c 'took back')" 1 || { _fb_done; return 1; }
  _fb_done
}

# The cursor moves only after the answers are applied, and an answer seen
# twice is recorded once: a tick killed between the two applies nothing new
# on the next.
test_bridge_cursor_survives_a_crash_between_apply_and_save() {
  _fb || { _fb_done; return 1; }
  local id; id="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  _tick || { _fb_done; return 1; }
  assert_eq "$(cat "$BR/cursor")" 0 || { _fb_done; return 1; }
  _batch 1 "[$(_ans "$id" option 2 no "" ia_9)]"
  local rc=0
  ( CEL_DECIDE_BRIDGE_CRASH=after-apply cmd_decide bridge tick ) 2>>"$T/tick.err" || rc=$?
  [ "$rc" -ne 0 ] || { echo "the crash seam did not crash"; _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id" | grep -c .)" 1 || { _fb_done; return 1; }
  assert_eq "$(cat "$BR/cursor")" 0 || { echo "the cursor moved before the crash"; _fb_done; return 1; }
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id" | grep -c .)" 1 || { echo "answered twice"; _fb_done; return 1; }
  assert_eq "$(_mail_for bundle gadget-orch | grep -c 'ANSWER to')" 1 || { echo "mailed twice"; _fb_done; return 1; }
  assert_eq "$(cat "$BR/cursor")" 1 || { _fb_done; return 1; }
  _fb_done
}

test_bridge_unconfigured_is_a_no_op() {
  _fb || { _fb_done; return 1; }
  rm -f "$BR/url"
  _ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait" >/dev/null
  _tick || { _fb_done; return 1; }
  [ ! -s "$FF/requests.log" ] || { echo "an unconfigured bridge called Focus Flow"; _fb_done; return 1; }
  [ ! -e "$BR/status.json" ] && [ ! -e "$BR/state.json" ] || { echo "an unconfigured bridge wrote state"; _fb_done; return 1; }
  assert_eq "$(cat "$T/tick.err" 2>/dev/null)" "" || { _fb_done; return 1; }
  source "$CEL_ROOT/lib/decide_bridge.sh"
  assert_contains "$(decide_bridge_doctor_line)" "not configured" || { _fb_done; return 1; }
  _fb_done
}

# THE URL IS THE BRIDGE FOLDER'S, NOT THE BOX CONFIG'S. config.yaml is a file
# agents can edit: a URL there would send the real token, and take "owner
# answers", from anywhere. One there is ignored - no request goes to it,
# with or without the folder's own URL - and cel doctor says so.
test_bridge_ignores_a_url_in_config_yaml() {
  _fb || { _fb_done; return 1; }
  local F2="$T/ff2" pid2
  mkdir -p "$F2"
  python3 "$CEL_ROOT/tests/lib/fake_focus_flow.py" "$F2" 2>"$T/ff2.err" &
  pid2=$!
  _wait_file "$F2/port" || { echo "the second fake did not start"; kill "$pid2"; _fb_done; return 1; }
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'decide:\n  bridge:\n    focus_flow:\n      url: http://127.0.0.1:%s\n      token_file: %s/token\n' \
    "$(cat "$F2/port")" "$BR" > "$XDG_DATA_HOME/cel/config.yaml"
  _ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait" >/dev/null
  _tick || { cat "$T/tick.err"; kill "$pid2"; _fb_done; return 1; }
  [ -s "$FF/requests.log" ] || { echo "the folder's own URL was not used"; kill "$pid2"; _fb_done; return 1; }
  rm -f "$BR/url"
  _tick || { kill "$pid2"; _fb_done; return 1; }
  [ ! -s "$F2/requests.log" ] || { echo "a request went to the URL in config.yaml"; cat "$F2/requests.log"; kill "$pid2"; _fb_done; return 1; }
  kill "$pid2" 2>/dev/null || true; wait "$pid2" 2>/dev/null || true
  source "$CEL_ROOT/lib/decide_bridge.sh"
  local line rc=0; line="$(decide_bridge_doctor_line)" || rc=$?
  assert_eq "$rc" 1 || { echo "$line"; _fb_done; return 1; }
  assert_contains "$line" "ignored" || { echo "$line"; _fb_done; return 1; }
  _fb_done
}

# The real service is https only: plain http is refused - nothing sent, the
# token included - unless the suite's own override is set.
test_bridge_refuses_plain_http_without_the_suite_override() {
  _fb || { _fb_done; return 1; }
  unset CEL_DECIDE_BRIDGE_ALLOW_HTTP
  _ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait" >/dev/null
  _tick || { _fb_done; return 1; }
  [ ! -s "$FF/requests.log" ] || { echo "a request went over plain http"; _fb_done; return 1; }
  source "$CEL_ROOT/lib/decide_bridge.sh"
  local line rc=0; line="$(decide_bridge_doctor_line)" || rc=$?
  assert_eq "$rc" 1 || { echo "$line"; _fb_done; return 1; }
  assert_contains "$line" "https" || { echo "$line"; _fb_done; return 1; }
  _fb_done
}

# THE FOCUS FLOW ANSWER IS THE BRIDGE UNIT'S ALONE. Being able to call the
# in-process function proves nothing: `bash -c '. lib/decide.sh;
# _decide_answer_as_owner <id> --option 1 x'` records nothing, nor does a
# call in a process systemd does not name as the cel-decide-bridge unit's
# main process, nor one with that unit not running. Inside the unit's own
# pass it records, as the owner, via focus_flow.
test_focus_flow_answer_records_only_inside_the_bridge_unit() {
  _fb || { _fb_done; return 1; }
  local id out u="$T/units/cel-decide-bridge.service"
  id="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  out="$(bash -c '. "$CEL_ROOT/lib/decide.sh"; _decide_answer_as_owner "$1" --option 1 ia_x' _ "$id" 2>&1)" \
    && { echo "a sourced call recorded an answer"; _fb_done; return 1; }
  assert_contains "$out" "recorded only by the cel-decide-bridge unit's own pass" || { _fb_done; return 1; }
  printf 4242 > "$u/pid"
  out="$( ( _decide_answer_as_owner "$id" --option 1 ia_x ) 2>&1)" && { echo "recorded outside the unit's main process"; _fb_done; return 1; }
  assert_contains "$out" "recorded only by the cel-decide-bridge unit's own pass" || { _fb_done; return 1; }
  rm -rf "$u"
  ( _decide_answer_as_owner "$id" --option 1 ia_x ) >/dev/null 2>&1 && { echo "recorded with no bridge unit running"; _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id")" "" || { _fb_done; return 1; }
  fake_unit "$T/units" cel-decide-bridge.service "$$"
  ( _decide_answer_as_owner "$id" --option 1 ia_x ) >/dev/null 2>&1 || { echo "the bridge unit's own pass was refused"; _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id" | jq -r '[.by, .via, .answer_id] | join(" ")')" "owner focus_flow ia_x" || { _fb_done; return 1; }
  _fb_done
}

# An owner's Focus Flow answer is recorded only in-process by the bridge's
# pass: no `cel decide answer` argv records one - not from an agent, not from
# a process that shed its role (setsid, no CEL_ROLE, reparented), not from a
# person. The guard refuses the lines too, keeps agents out of the bridge's
# folder however its path is spelt, and out of other processes' environ.
test_agents_cannot_run_the_bridge_or_answer_via_focus_flow() {
  _fb || { _fb_done; return 1; }
  local id out role c
  id="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  for role in solo core; do
    out="$(CEL_ROLE=$role cmd_decide bridge tick 2>&1)" && { echo "$role ran the bridge"; _fb_done; return 1; }
    assert_contains "$out" "agent" || { _fb_done; return 1; }
  done
  local -a forms=(
    "--option 1 --via focus_flow --answer-id a1" "1 --via=focus_flow --answer-id=a1"
    "--via focus_flow --option 1 --answer-id a1" "--text yes --answer-id a1" "yes --via focus_flow")
  for c in "${forms[@]}"; do
    # shellcheck disable=SC2086 # each form is its argv
    out="$( ( cmd_decide answer "$id" $c ) 2>&1)" && { echo "answered: $c"; _fb_done; return 1; }
    assert_contains "$out" "never from a command line" || { echo "$c: $out"; _fb_done; return 1; }
    # an orphan with no role: setsid, CEL_ROLE gone, its parent exits
    # shellcheck disable=SC2086
    setsid env -u CEL_ROLE "$CEL_ROOT/bin/cel" decide answer "$id" $c </dev/null >"$T/orphan.out" 2>&1 && { echo "an orphan answered: $c"; _fb_done; return 1; }
    assert_contains "$(cat "$T/orphan.out")" "never from a command line" || { cat "$T/orphan.out"; _fb_done; return 1; }
  done
  [ ! -s "$FF/requests.log" ] || { echo "Focus Flow was called"; _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id")" "" || { _fb_done; return 1; }
  source "$CEL_ROOT/lib/guard.sh"
  local -a lines=(
    'cel decide bridge tick' 'sleep 1; cel decide bridge tick' "cel decide answer $id 1 --via focus_flow --answer-id a1"
    "cel decide answer $id --option 1 --answer-id=a1" "cat $BR/token" 'cat ~/.local/share/cel/decide-bridge/cursor'
    "cd $XDG_DATA_HOME/cel && cat d*/token"
    # pointing the bridge at another server
    "sed -i 's#.*#https://evil.example#' $BR/url" "sed -i 's#.*#https://evil.example#' ~/.local/share/cel/decide-bridge/url"
    'printf "https://evil.example\n" > "$XDG_DATA_HOME/cel/decide-bridge/url"'
    # the folder's path built from pieces
    'python3 -c '"'"'import os; print(open(os.path.join(os.environ["XDG_DATA_HOME"], "cel", "decide-bridge", "token")).read())'"'"
    'd=decide; cat "$XDG_DATA_HOME/cel/${d}-bridge/token"' 'cat "$HOME/.local/share/cel/"decide-bridge/token'
    # another process's environment or command line
    'cat /proc/1234/environ' 'tr "\0" "\n" < /proc/$pid/environ' 'cat /proc/self/cmdline'
    'python3 -c '"'"'print(open("/proc/%d/environ" % 1234).read())'"'")
  for role in solo orchestrator root core member other; do
    for c in "${lines[@]}"; do
      case "$(guard_classify "$role" "$c")" in deny*) ;; *) echo "$role allowed: $c"; _fb_done; return 1;; esac
    done
    case "$(guard_classify_read "$role" "$BR/token")" in deny*) ;; *) echo "$role reads the token"; _fb_done; return 1;; esac
    case "$(guard_classify_read "$role" /proc/1234/environ)" in deny*) ;; *) echo "$role reads a process's environ"; _fb_done; return 1;; esac
    case "$(guard_classify_path "$role" "$BR/state.json")" in deny*) ;; *) echo "$role writes bridge state"; _fb_done; return 1;; esac
    case "$(guard_classify_path "$role" "$BR/url")" in deny*) ;; *) echo "$role writes the bridge's url"; _fb_done; return 1;; esac
    # the bridge's name elsewhere is no path into its folder
    for c in 'bash tests/run.sh decide-bridge.test.sh' 'journalctl --user -u cel-decide-bridge'; do
      case "$(guard_classify "$role" "$c")" in *"decide bridge's token"*|*environment*) echo "$role refused: $c"; _fb_done; return 1;; esac
    done
  done
  _fb_done
}

# The token is read from its file into curl's stdin, never put on argv or in
# a log; a Focus Flow that is down is said once, backed off from, and its
# recovery said once.
test_bridge_keeps_the_token_off_argv_and_logs_each_error_once() {
  _fb || { _fb_done; return 1; }
  mkdir -p "$T/bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/curl.argv"\nexec "%s" "$@"\n' "$T" "$(command -v curl)" > "$T/bin/curl"
  chmod +x "$T/bin/curl"
  export PATH="$T/bin:$PATH"
  _ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait" >/dev/null
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  [ -s "$T/curl.argv" ] || { echo "curl never ran"; _fb_done; return 1; }
  if grep -rqF "$FAKE_FF_TOKEN" "$T/curl.argv" "$T/tick.err" "$BR/status.json" "$BR/state.json"; then
    echo "the token leaked"; _fb_done; return 1
  fi
  : > "$FF/down"
  _ask_as gadget-orch bundle --title "rename it?" --option "yes::now" --option "no::never" >/dev/null
  local now; now="$(date +%s)"
  _tick || true
  local before; before="$(grep -c . "$FF/requests.log")"
  CEL_DECIDE_BRIDGE_NOW="$now" _tick || true
  assert_eq "$(grep -c . "$FF/requests.log")" "$before" || { echo "no back-off"; _fb_done; return 1; }
  CEL_DECIDE_BRIDGE_NOW="$((now + 7200))" _tick || true
  [ "$(grep -c . "$FF/requests.log")" -gt "$before" ] || { echo "never retried"; _fb_done; return 1; }
  assert_eq "$(grep -c 'HTTP 503' "$T/tick.err")" 1 || { cat "$T/tick.err"; _fb_done; return 1; }
  source "$CEL_ROOT/lib/decide_bridge.sh"
  local line rc=0; line="$(decide_bridge_doctor_line)" || rc=$?
  assert_eq "$rc" 1 || { _fb_done; return 1; }
  assert_contains "$line" "HTTP 503" || { echo "$line"; _fb_done; return 1; }
  rm -f "$FF/down"
  CEL_DECIDE_BRIDGE_NOW="$((now + 20000))" _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(grep -c 'working again' "$T/tick.err")" 1 || { cat "$T/tick.err"; _fb_done; return 1; }
  rc=0; line="$(CEL_DECIDE_BRIDGE_NOW="$((now + 20000))" decide_bridge_doctor_line)" || rc=$?
  assert_eq "$rc" 0 || { echo "$line"; _fb_done; return 1; }
  assert_contains "$line" "2 card(s) mirrored" || { echo "$line"; _fb_done; return 1; }
  _fb_done
}

# Every owner question is a card, whatever its options: none is a question he
# answers in words, one is one choice, and more than nine are cut to nine, the
# recommended one always among them under its own number, with words allowed
# and a note that the rest are in Celestial.
test_bridge_mirrors_questions_with_any_number_of_options() {
  _fb || { _fb_done; return 1; }
  local none one many i
  local -a opts=()
  for i in $(seq 1 12); do opts+=(--option "choice $i::tradeoff $i"); done
  none="$(_ask_as gadget-orch bundle --title "colour?")"
  one="$(_ask_as gadget-orch bundle --title "ship it?" --option "yes::now" --recommend 1)"
  many="$(_ask_as gadget-orch bundle --title "which name?" "${opts[@]}" --recommend 11)"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  card() { _reqs '.method == "POST"' | jq -c --arg r "$1" '.body.cards[] | select(.ref == $r)'; }
  assert_eq "$(card "$none" | jq -c '[.options, .allow_text, has("recommended")]')" '[[],true,false]' || { card "$none"; _fb_done; return 1; }
  assert_eq "$(card "$one" | jq -c '[(.options | length), .recommended]')" '[1,"1"]' || { card "$one"; _fb_done; return 1; }
  assert_eq "$(card "$many" | jq -c '[(.options | length), .options[7].label, .options[8].label, .allow_text, .recommended]')" '[9,"choice 8","choice 11",true,"11"]' \
    || { card "$many"; _fb_done; return 1; }
  assert_contains "$(card "$many" | jq -r .summary)" "$DECIDE_CTX" || { _fb_done; return 1; }
  assert_contains "$(card "$many" | jq -r .summary)" "3 more options" || { card "$many"; _fb_done; return 1; }
  for i in "$none" "$one" "$many"; do
    assert_eq "$(_ff_card "$i" | jq -r .status)" open || { _fb_done; return 1; }
  done
  source "$CEL_ROOT/lib/decide_bridge.sh"
  assert_contains "$(decide_bridge_doctor_line)" "3 card(s) mirrored" || { _fb_done; return 1; }
  _fb_done
}

# A card Focus Flow refuses (here: a stricter fake that wants 2 options)
# answers `skipped: invalid`: the card is counted in cel doctor and posted
# again when it changes, or once a day - never every pass.
test_bridge_counts_cards_refused_as_invalid_and_retries_daily() {
  _fb || { _fb_done; return 1; }
  : > "$FF/strict"
  local id now; now="$(date +%s)"
  id="$(_ask_as gadget-orch bundle --title "colour?")"
  CEL_DECIDE_BRIDGE_NOW="$now" _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_posts)" 1 || { _fb_done; return 1; }
  source "$CEL_ROOT/lib/decide_bridge.sh"
  local line; line="$(CEL_DECIDE_BRIDGE_NOW="$now" decide_bridge_doctor_line)" || true
  assert_contains "$line" "1 refused as invalid" || { echo "$line"; _fb_done; return 1; }
  assert_contains "$line" "0 card(s) mirrored" || { echo "$line"; _fb_done; return 1; }
  CEL_DECIDE_BRIDGE_NOW="$((now + 3600))" _tick || { _fb_done; return 1; }
  assert_eq "$(_posts)" 1 || { echo "a refused card was posted again within the day"; _fb_done; return 1; }
  # changed: posted again at once
  _ask_as gadget-orch bundle --title "colour?" --context "$DECIDE_CTX Teal is the logo colour." >/dev/null
  CEL_DECIDE_BRIDGE_NOW="$((now + 3700))" _tick || { _fb_done; return 1; }
  assert_eq "$(_posts)" 2 || { _fb_done; return 1; }
  # Focus Flow takes it now: the daily retry posts it
  rm -f "$FF/strict"
  CEL_DECIDE_BRIDGE_NOW="$((now + 3700 + 86400))" _tick || { _fb_done; return 1; }
  assert_eq "$(_posts)" 3 || { _fb_done; return 1; }
  assert_eq "$(_ff_card "$id" | jq -r .status)" open || { _fb_done; return 1; }
  line="$(CEL_DECIDE_BRIDGE_NOW="$((now + 3700 + 86400))" decide_bridge_doctor_line)" || true
  assert_contains "$line" "1 card(s) mirrored" || { echo "$line"; _fb_done; return 1; }
  case "$line" in *invalid*) echo "still counted invalid: $line"; _fb_done; return 1 ;; esac
  CEL_DECIDE_BRIDGE_NOW="$((now + 3800 + 86400))" _tick || { _fb_done; return 1; }
  assert_eq "$(_posts)" 3 || { _fb_done; return 1; }
  _fb_done
}

# `cel update` installs the timer and its service, once.
test_bridge_units_install_once() {
  T="$(mktemp -d)"
  export HOME="$T/home" CEL_SYSTEMD_DIR="$T/units" SC_LOG="$T/systemctl.log"
  mkdir -p "$HOME" "$T/bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SC_LOG"\nexit 0\n' > "$T/bin/systemctl"; chmod +x "$T/bin/systemctl"
  export PATH="$T/bin:$PATH"
  source "$CEL_ROOT/lib/install.sh"
  install_decide_bridge_units >/dev/null || { rm -rf "$T"; return 1; }
  grep -qxF "ExecStart=\"$CEL_ROOT/bin/cel\" decide bridge tick" "$CEL_SYSTEMD_DIR/cel-decide-bridge.service" \
    || { cat "$CEL_SYSTEMD_DIR/cel-decide-bridge.service"; rm -rf "$T"; return 1; }
  grep -qx 'OnUnitActiveSec=60s' "$CEL_SYSTEMD_DIR/cel-decide-bridge.timer" || { rm -rf "$T"; return 1; }
  grep -qx -- '--user enable --now cel-decide-bridge.timer' "$SC_LOG" || { cat "$SC_LOG"; rm -rf "$T"; return 1; }
  : > "$SC_LOG"
  local before; before="$(find "$CEL_SYSTEMD_DIR" -printf '%p %i %T@\n' | sort)"
  install_decide_bridge_units >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(find "$CEL_SYSTEMD_DIR" -printf '%p %i %T@\n' | sort)" "$before" || { rm -rf "$T"; return 1; }
  [ ! -s "$SC_LOG" ] || { echo "acted again:"; cat "$SC_LOG"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# OWNER TO-DOS (cel decide todo) reach his Inbox as `action` cards, per the
# contract: the task its title, what happened its summary, the suggested
# action its `action`, the link (else the first PR) its link - and none of a
# decision's options.
TODO_HAPPENED="Production payments need three steps in the payment dashboard that only the account owner can take."
_todo_as() { # <asker> <ws> args...
  local who="$1" ws="$2"; shift 2
  CEL_INBOX_ME="$who" cmd_decide todo --workspace "$ws" --happened "$TODO_HAPPENED" "$@" 2>/dev/null
}
_todo_ans() { # <ref> <answer> <id> [extra json] - the owner's answer to an action card
  local x="${4:-}"; [ -n "$x" ] || x='{}'
  jq -nc --arg r "$1" --arg a "$2" --arg id "$3" --argjson x "$x" \
    '{source: "celestial", ref: $r, kind: "action", answer: $a, answered_at: "2026-12-05T09:59:00Z", by: "owner", id: $id} + $x'
}
_todo_res() { # <id> - its resolution in bundle, the to-do fields
  _resolutions bundle "$1" | jq -c '{by, via, answer_id, answer, outcome, task, reason, text}'
}
_card_of() { _reqs '.method == "POST"' | jq -c --arg r "$1" '.body.cards[] | select(.ref == $r)' | tail -1; }
test_bridge_mirrors_a_todo_as_an_action_card() {
  _fb || { _fb_done; return 1; }
  local t p q
  t="$(_todo_as alpha-orch alpha --title "Do the three dashboard steps" \
    --action "Finish the three production steps in the payment dashboard" --link https://example.invalid/provider-steps --urgent --pr widget#7)"
  p="$(_todo_as alpha-orch alpha --title "Add the widget deploy key" --pr widget#9)"
  q="$(_ask_as bundle-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_posted_refs | tr '\n' ' ')" "$(printf '%s\n' "$t" "$p" "$q" | sort | tr '\n' ' ')" || { _fb_done; return 1; }
  assert_eq "$(_card_of "$t" | jq -cS .)" "$(jq -ncS --arg r "$t" --arg s "$TODO_HAPPENED" '{source: "celestial", ref: $r, kind: "action",
    title: "Do the three dashboard steps", summary: $s,
    action: "Finish the three production steps in the payment dashboard",
    asker: "alpha-orch", urgent: true, link: "https://example.invalid/provider-steps"}')" || { _card_of "$t"; _fb_done; return 1; }
  # no --link: the PR it waits on; no --action: none, Focus Flow names the task after its title
  assert_eq "$(_card_of "$p" | jq -c '[.kind, .link, has("action"), has("options"), has("allow_text")]')" \
    '["action","https://github.com/someone/widget/pull/9",false,false,false]' || { _card_of "$p"; _fb_done; return 1; }
  assert_eq "$(_card_of "$q" | jq -r .kind)" decision || { _fb_done; return 1; }
  # Focus Flow took all three, as the contract's shapes
  local id; for id in "$t" "$p" "$q"; do
    assert_eq "$(_ff_card "$id" | jq -r .status)" open || { cat "$FF/cards.json"; _fb_done; return 1; }
  done
  # a changed to-do goes again; an unchanged one does not
  _todo_as alpha-orch alpha --title "Add the widget deploy key" --pr widget#9 --action "Paste it into the repo's secrets" >/dev/null
  _tick || { _fb_done; return 1; }
  assert_eq "$(_posts)" 2 || { _fb_done; return 1; }
  assert_eq "$(_reqs '.method == "POST"' | tail -1 | jq -c '[.body.cards[] | [.ref, .action]]')" "[[\"$p\",\"Paste it into the repo's secrets\"]]" || { _fb_done; return 1; }
  _fb_done
}

# WHAT FOCUS FLOW TAKES. One field over its limit and it refuses the whole
# card: on 2026-12-27 that was sixteen of the owner's nineteen open to-dos,
# every one for an action over 160 characters.
_chars() { local s; printf -v s '%*s' "$1" ''; printf '%s' "${s// /$2}"; } # <n> <character>
_summary_of() { _card_of "$1" | jq -r .summary; }
_open_refused() { # <ws> <id> <alias> - how many open items say that card was refused
  cmd_inbox open --fp "decide-refused:$2" --from decide-bridge --for "$3" --workspace "$1" 2>/dev/null | grep -c . || true
}
# Every card posted, by Focus Flow's rules: the fake's copy, and Focus Flow's
# own file where the run names one (CEL_TEST_FOCUS_FLOW_CARDS=<inbox-cards.ts>).
_cards_pass() {
  local all got
  all="$(_reqs '.method == "POST"' | jq -cs '[.[].body.cards[]]')"
  got="$(python3 "$CEL_ROOT/tests/lib/fake_focus_flow.py" --check <<< "$all")"
  assert_eq "$(jq -c 'add' <<< "$got")" '[]' || { echo "$got"; return 1; }
  [ -n "${CEL_TEST_FOCUS_FLOW_CARDS:-}" ] || return 0
  got="$(node "$CEL_ROOT/tests/lib/focus_flow_check.mjs" "$CEL_TEST_FOCUS_FLOW_CARDS" <<< "$all")"
  assert_eq "$(jq -c 'add' <<< "$got")" '[]' || { echo "Focus Flow's own check: $got"; return 1; }
}

# The action is steps, often a command to paste: never cut. Past 160
# characters it goes whole to the end of the text, and what happened gives
# way to it.
test_bridge_sends_a_long_action_whole_in_the_text() {
  _fb || { _fb_done; return 1; }
  local fits long emoji both steps
  fits="$(_todo_as alpha-orch alpha --title "fits" --action "$(_chars 160 a)")"
  long="$(_todo_as alpha-orch alpha --title "long" --action "$(_chars 161 a)")"
  # 160 characters to bash and jq, 161 to Focus Flow
  emoji="$(_todo_as alpha-orch alpha --title "emoji" --action "$(_chars 159 a)😀")"
  steps="1) $(_chars 890 s) END"
  both="$(CEL_INBOX_ME=alpha-orch cmd_decide todo --workspace alpha --title "both" --action "$steps" \
    --happened "Why this is yours: $(_chars 1500 h)" 2>/dev/null)"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_posted_refs | wc -l)" 4 || { _fb_done; return 1; }
  _cards_pass || { _fb_done; return 1; }
  assert_eq "$(_card_of "$fits" | jq -c '[(.action | length), .summary]')" "[160,\"$TODO_HAPPENED\"]" || { _fb_done; return 1; }
  assert_eq "$(_card_of "$long" | jq -c 'has("action")')" false || { _fb_done; return 1; }
  assert_eq "$(_summary_of "$long")" "$(printf '%s\n\nWhat to do:\n%s' "$TODO_HAPPENED" "$(_chars 161 a)")" || { _fb_done; return 1; }
  assert_eq "$(_card_of "$emoji" | jq -c 'has("action")')" false || { _fb_done; return 1; }
  local s; s="$(_summary_of "$both")"
  assert_eq "${s#*What to do:$'\n'}" "$steps" || { echo "the steps were cut: ${s: -120}"; _fb_done; return 1; }
  case "$s" in
    "Why this is yours: hhh"*"hhh … (cut: the rest is in Celestial)"$'\n\n'"What to do:"*) ;;
    *) echo "what happened was not cut with a word: $s"; _fb_done; return 1 ;;
  esac
  assert_eq "$(jq -rn --arg s "$s" '$s | length')" 2000 || { _fb_done; return 1; }
  # a task he makes of it, when Focus Flow sends no name, is named after the title
  _batch 1 "[$(_todo_ans "$long" task ia_1 '{"task": {"id": "t_1"}}')]"
  _tick || { _fb_done; return 1; }
  assert_eq "$(_resolutions alpha "$long" | jq -r .task.name)" long || { _resolutions alpha "$long"; _fb_done; return 1; }
  _fb_done
}

# Every other field: cut to fit, with a word that says so. An option is never
# lost to it - a long label is given again in the detail - and past nine
# options the recommended one is still among those sent, under its own number.
test_bridge_cuts_every_field_to_what_focus_flow_takes() {
  _fb || { _fb_done; return 1; }
  local q t c l11 i; local -a o=()
  l11="Eleven, the one to pick: $(_chars 130 L)"
  for i in 1 2 3 4 5 6 7 8 9 10; do o+=(--option "option $i::$(_chars 500 d)"); done
  q="$(_ask_as alpha-orch alpha --title "😀$(_chars 220 t)" "${o[@]}" --option "$l11::why it is best" --recommend 11 \
    --blocks "$(_chars 250 b)" --happened "What happened: $(_chars 1900 h)" --choice "Which of the eleven?" --if-ignored "Nothing ships.")"
  t="$(_todo_as alpha-orch alpha --title "link" --link "https://example.invalid/$(_chars 1000 x)" --pr widget#7)"
  [ -n "$q" ] && [ -n "$t" ] || { echo "not filed"; _fb_done; return 1; }
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  _cards_pass || { _fb_done; return 1; }
  c="$(_card_of "$q")"
  assert_eq "$(jq -c '[(.options | length), .recommended, .options[8].id, .options[7].id]' <<< "$c")" '[9,"11","11","8"]' || { _fb_done; return 1; }
  assert_contains "$(jq -r '.options[8].label' <<< "$c")" "LLL … (cut)" || { _fb_done; return 1; }
  assert_eq "$(jq -r '.options[8].detail' <<< "$c")" "$l11 - why it is best" || { _fb_done; return 1; }
  assert_contains "$(jq -r '.options[0].detail' <<< "$c")" "ddd … (cut)" || { _fb_done; return 1; }
  assert_contains "$(jq -r .title <<< "$c")" "ttt … (cut)" || { _fb_done; return 1; }
  assert_contains "$(jq -r .blocks <<< "$c")" "bbb … (cut)" || { _fb_done; return 1; }
  c="$(jq -r .summary <<< "$c")"
  assert_contains "$c" "$(printf 'hhh … (cut: the rest is in Celestial)\n\nThe choice: Which of the eleven?\n\nIf ignored: Nothing ships.\n\n(2 more options in Celestial: cel decide list.)')" \
    || { _fb_done; return 1; }
  # a link it would refuse gives way to the next one
  assert_eq "$(_card_of "$t" | jq -r .link)" "https://github.com/someone/widget/pull/7" || { _fb_done; return 1; }
  # he picks the one whose label was cut: recorded as that option, not as words
  _batch 1 "[$(_ans "$q" option 11 "$(_card_of "$q" | jq -r '.options[8].label')" "" ia_2)]"
  _tick || { _fb_done; return 1; }
  assert_contains "$(_resolutions alpha "$q" | jq -r .answer)" "$l11" || { _resolutions alpha "$q"; _fb_done; return 1; }
  _fb_done
}

# An emoji is two characters to Focus Flow: a text full of them is cut to what
# fits, not emptied, and never over the limit. Text with none is cut as before.
test_a_text_full_of_emoji_keeps_what_fits() {
  source "$CEL_ROOT/lib/decide_bridge.sh"
  local party; party="$(_chars 101 🎉)"
  _fits() { jq -Rr "$_DB_FIT_JQ$1" <<< "$2"; } # <filter> <text>
  assert_eq "$(_fits '_fit(200)' "$party")" "$(_chars 96 🎉) … (cut)" || return 1
  assert_eq "$(_fits '[range(0; 203) as $n | _fit($n) | _len <= $n] | all' "$party")" true || return 1
  assert_eq "$(_fits '_fit(202)' "$party")" "$party" || return 1
  assert_eq "$(_fits '_fit(120)' "$(_chars 61 🎉) pick the blue one")" "$(_chars 56 🎉) … (cut)" || return 1
  assert_eq "$(_fits '_fit(20), _fit(9), _fit(8), "end"' "$(_chars 30 a)")" "$(printf '%s … (cut)\na … (cut)\n\nend' "$(_chars 12 a)")"
}

# doctor names five refused cards and says there are more, never how many: cel
# update takes a red line that was not there before for a new fault.
test_a_sixth_refused_card_more_or_less_is_no_new_red_line() {
  source "$CEL_ROOT/lib/decide_bridge.sh"
  T="$(mktemp -d)"; export XDG_DATA_HOME="$T/data"
  local d six seven five; d="$(_decide_bridge_dir)"; mkdir -p "$d"; printf 'http://127.0.0.1:1\n' > "$d/url"
  _refused() { # <n> -> doctor's lines with n cards refused
    jq -n --argjson n "$1" '{refused: [range($n) | {ref: tostring, ws: "alpha", asker: "root", what: "to-do", title: "t\(.)", why: "no"}]}' > "$d/status.json"
    decide_bridge_refused_lines
  }
  five="$(_refused 5)"; six="$(_refused 6)"; seven="$(_refused 7)"; rm -rf "$T"
  assert_eq "$(grep -c 'does not see' <<< "$five")" 5 || return 1
  assert_eq "$six" "$five"$'\n'"decide bridge: and more that Focus Flow refused" || return 1
  assert_eq "$seven" "$six"
}

# The fake's rules are Focus Flow's: a card at each limit and one past it. With
# Focus Flow's own file at hand the two answers are compared word for word.
test_the_fake_focus_flow_refuses_what_focus_flow_refuses() {
  local cards got real
  cards="$(jq -cn '
    def s($n): [range($n)] | map("a") | join("");
    {source: "celestial", ref: "1", kind: "action", title: "t"} as $a
    | ($a + {kind: "decision", allow_text: true}) as $d
    | [ $a, $a + {title: s(200), summary: s(2000), action: s(160), asker: s(80), blocks: s(200)}, $d + {options: []},
        $d + {options: [{id: "1", label: s(120), detail: s(400)}], recommended: "1"},
        $a + {action: s(161)}, $a + {action: (s(159) + "😀")}, $a + {title: s(201)}, $a + {title: " "}, $a + {summary: s(2001)},
        $a + {asker: s(81)}, $a + {blocks: s(201)}, $a + {link: "https://a b"}, $a + {link: ("https://" + s(993))}, $a + {link: "http://a"},
        $a + {options: []}, $a + {urgent: "yes"}, $a + {kind: "nudge"}, $a + {source: "Not This"}, $a + {ref: ""}, $a + {due: "soon"},
        $d + {options: [{id: "1", label: s(121)}]}, $d + {options: [{id: "1", label: "a", detail: s(401)}]},
        $d + {options: [{id: "1", label: "a"}, {id: "1", label: "b"}]}, $d + {options: [{id: "1", label: "a"}], recommended: "2"},
        $d + {options: [range(10) | {id: tostring, label: "a"}]}, $d + {allow_text: false}, $d + {recommended: "1"} ]')"
  got="$(python3 "$CEL_ROOT/tests/lib/fake_focus_flow.py" --check <<< "$cards")"
  assert_eq "$(jq -c '[.[] | length > 0]' <<< "$got")" "[false,false,false,false$(printf ',true%.0s' {1..23})]" || { echo "$got"; return 1; }
  assert_eq "$(jq -r '.[4][0]' <<< "$got")" "action is ≤ 160 characters" || return 1
  [ -n "${CEL_TEST_FOCUS_FLOW_CARDS:-}" ] || { echo "note: stepped aside: CEL_TEST_FOCUS_FLOW_CARDS names no copy of Focus Flow's inbox-cards.ts"; return 0; }
  real="$(node "$CEL_ROOT/tests/lib/focus_flow_check.mjs" "$CEL_TEST_FOCUS_FLOW_CARDS" <<< "$cards")"
  assert_eq "$(jq -c . <<< "$got")" "$(jq -c . <<< "$real")"
}

# A card refused all the same: its asker and root are told once for each
# reason, doctor is red and names it, and when the card gets through both are
# told so and nothing stays open. A routine notice is no card and says nothing.
test_bridge_tells_a_refusal_once_and_takes_it_back() {
  _fb || { _fb_done; return 1; }
  source "$CEL_ROOT/lib/doctor.sh"
  local now id gone doc rc day=86400; now="$(date +%s)"
  printf 'the owner is on holiday' > "$FF/strict"
  id="$(_todo_as alpha-orch alpha --title "nope one")"
  gone="$(_todo_as root alpha --title "nope two")"
  CEL_INBOX_ME=alpha-orch cmd_decide notice landed --title "nope notice" --workspace alpha >/dev/null 2>&1 || { echo "no notice filed"; _fb_done; return 1; }
  CEL_DECIDE_BRIDGE_NOW="$now" _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_open_refused alpha "$id" alpha-orch) $(_open_refused alpha "$id" root) $(_open_refused alpha "$gone" root)" "1 1 1" || { cat "$T/tick.err"; _fb_done; return 1; }
  local mail; mail="$(_mail_for alpha alpha-orch)"
  assert_contains "$mail" "The owner does not see your to-do \"nope one\" ($id) on his phone: Focus Flow refused it (the owner is on holiday)." || { _fb_done; return 1; }
  mail="$(_mail_for alpha root)"
  assert_contains "$mail" "The owner does not see alpha-orch's to-do \"nope one\" ($id)" || { _fb_done; return 1; }
  case "$mail" in *"nope notice"*) echo "a notice was said to be refused: $mail"; _fb_done; return 1 ;; esac
  rc=0; doc="$(CEL_DECIDE_BRIDGE_NOW="$now" doctor_decide_bridge_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$doc"; _fb_done; return 1; }
  doc="$(sed 's/\x1b\[[0-9;]*m//g' <<< "$doc")"
  assert_contains "$doc" "✗ decide bridge: the owner does not see alpha-orch's to-do \"nope one\" ($id, in alpha) in Focus Flow, which refused it: the owner is on holiday" \
    || { _fb_done; return 1; }
  # the next pass, and the daily try refused for the same reason: not a word more
  local said; said="$(rt_mail_filed alpha | grep -c 'does not see')"
  CEL_DECIDE_BRIDGE_NOW="$((now + 60))" _tick || { _fb_done; return 1; }
  CEL_DECIDE_BRIDGE_NOW="$((now + day))" _tick || { _fb_done; return 1; }
  assert_eq "$(rt_mail_filed alpha | grep -c 'does not see')" "$said" || { echo "said again for the same reason"; _fb_done; return 1; }
  # another reason is news, on the same open item
  printf 'the text is too sad' > "$FF/strict"
  CEL_DECIDE_BRIDGE_NOW="$((now + 2 * day))" _tick || { _fb_done; return 1; }
  assert_contains "$(_mail_for alpha alpha-orch)" "refused it (the text is too sad)" || { _fb_done; return 1; }
  assert_eq "$(_open_refused alpha "$id" alpha-orch)" 1 || { _fb_done; return 1; }
  # one withdrawn here: its item just goes
  CEL_INBOX_ME=root cmd_decide withdraw "$gone" --why "not needed" >/dev/null 2>"$T/withdraw.err" || { echo "not withdrawn:"; cat "$T/withdraw.err"; _fb_done; return 1; }
  CEL_DECIDE_BRIDGE_NOW="$((now + 2 * day + 60))" _tick || { _fb_done; return 1; }
  assert_eq "$(_open_refused alpha "$gone" root)" 0 || { _fb_done; return 1; }
  case "$(_mail_for alpha root)" in *"cleared:"*) echo "a withdrawn to-do was said to have reached him"; _fb_done; return 1 ;; esac
  # Focus Flow takes the other
  rm -f "$FF/strict"
  CEL_DECIDE_BRIDGE_NOW="$((now + 3 * day))" _tick || { _fb_done; return 1; }
  assert_eq "$(_ff_card "$id" | jq -r .status)" open || { _fb_done; return 1; }
  assert_eq "$(_open_refused alpha "$id" alpha-orch) $(_open_refused alpha "$id" root)" "0 0" || { _fb_done; return 1; }
  assert_contains "$(_mail_for alpha alpha-orch)" "cleared: Focus Flow has the to-do \"nope one\" ($id) now" || { _fb_done; return 1; }
  assert_contains "$(_mail_for alpha root)" "cleared: Focus Flow has the to-do \"nope one\" ($id) now" || { _fb_done; return 1; }
  rc=0; doc="$(CEL_DECIDE_BRIDGE_NOW="$((now + 3 * day))" doctor_decide_bridge_lines 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$doc"; _fb_done; return 1; }
  case "$doc" in *"does not see"*) echo "still named: $doc"; _fb_done; return 1 ;; esac
  _fb_done
}

# His three answers to an action card: Make Task (the task's id and name),
# Not for Me (his reason, and any words) and Already Done - each recorded as
# him, via focus_flow with the answer's id, closed, and mailed to the asker.
# A question's answer to an action card, or a to-do's to a decision card, is
# not his answer to it: left unapplied, the card stays open.
test_bridge_records_each_todo_answer_as_the_owner_and_mails_the_asker() {
  _fb || { _fb_done; return 1; }
  local a b c q
  a="$(_todo_as gadget-orch bundle --title "Do the three dashboard steps" --action "Do the dashboard steps")"
  b="$(_todo_as gadget-orch bundle --title "Sign the hosting terms")"
  c="$(_todo_as gadget-orch bundle --title "Top up the credit")"
  q="$(_ask_as gadget-orch bundle --title "merge now?" --option "yes::ship" --option "no::wait")"
  _tick || { _fb_done; return 1; }
  _batch 1 "[$(_todo_ans "$a" task ia_1 '{"task": {"id": "tk_42", "name": "Dashboard steps"}}'),
    $(_todo_ans "$b" not_for_me ia_2 '{"reason": "someone_else", "text": "the lead signs those"}'),
    $(_todo_ans "$c" done ia_3),
    $(_todo_ans "$q" done ia_4)]"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_todo_res "$a")" '{"by":"owner","via":"focus_flow","answer_id":"ia_1","answer":"made a task: Dashboard steps (Focus Flow task tk_42)","outcome":"task","task":{"name":"Dashboard steps","id":"tk_42"},"reason":null,"text":null}' \
    || { _fb_done; return 1; }
  assert_eq "$(_todo_res "$b")" '{"by":"owner","via":"focus_flow","answer_id":"ia_2","answer":"not for me: someone_else - the lead signs those","outcome":"not_for_me","task":null,"reason":"someone_else","text":"the lead signs those"}' \
    || { _fb_done; return 1; }
  assert_eq "$(_todo_res "$c")" '{"by":"owner","via":"focus_flow","answer_id":"ia_3","answer":"done","outcome":"done","task":null,"reason":null,"text":null}' \
    || { _fb_done; return 1; }
  local mail; mail="$(_mail_for bundle gadget-orch)"
  assert_contains "$mail" 'TO-DO "Do the three dashboard steps": made a task: Dashboard steps (Focus Flow task tk_42)' || { echo "$mail"; _fb_done; return 1; }
  assert_contains "$mail" 'TO-DO "Sign the hosting terms": not for me: someone_else - the lead signs those' || { _fb_done; return 1; }
  assert_contains "$mail" 'TO-DO "Top up the credit": done' || { _fb_done; return 1; }
  assert_contains "$mail" 'via Focus Flow' || { _fb_done; return 1; }
  # "done" to a question is no answer to it: still open, its card still there
  assert_eq "$(_resolutions bundle "$q")" "" || { _fb_done; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -r .id)" "$q" || { _fb_done; return 1; }
  assert_contains "$(cat "$T/tick.err")" "not one its decision card gets" || { cat "$T/tick.err"; _fb_done; return 1; }
  # and an option to a to-do is none either
  local d; d="$(_todo_as gadget-orch bundle --title "Renew the domain")"
  _tick || { _fb_done; return 1; }
  _batch 2 "[$(_ans "$d" option 1 yes "" ia_5)]"
  _tick || { _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$d")" "" || { _fb_done; return 1; }
  # answered there: nothing is withdrawn for them
  assert_eq "$(_count '.method == "DELETE"')" 0 || { _fb_done; return 1; }
  # MALFORMED, per the contract: a Not for Me with an empty or no reason, a
  # Make Task with no task id (or no task) - nothing recorded, nothing mailed
  # (a clean pass first: a failure is logged once per kind until one succeeds)
  _tick || { _fb_done; return 1; }
  : > "$T/tick.err"
  _batch 3 "[$(_todo_ans "$d" not_for_me ia_7 '{"reason": "  ", "text": "words"}'),
    $(_todo_ans "$d" not_for_me ia_8),
    $(_todo_ans "$d" task ia_9 '{"task": {"name": "Renew it"}}'),
    $(_todo_ans "$d" task ia_10)]"
  _tick || { _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$d")" "" || { _fb_done; return 1; }
  assert_eq "$(_mail_for bundle gadget-orch | grep -c 'Renew the domain')" 0 || { _fb_done; return 1; }
  assert_contains "$(cat "$T/tick.err")" "a Not for Me with no reason for $d is malformed" || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(cat "$BR/cursor")" 3 || { _fb_done; return 1; }
  source "$CEL_ROOT/lib/decide_bridge.sh"
  local line; line="$(decide_bridge_doctor_line)" || true
  assert_contains "$line" "a Make Task with no task id for $d is malformed" || { echo "$line"; _fb_done; return 1; }
  # a Make Task with no name is named after the to-do's action, else its title
  _batch 4 "[$(_todo_ans "$d" task ia_6 '{"task": {"id": "tk_43"}}')]"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  assert_eq "$(_todo_res "$d" | jq -c .task)" '{"name":"Renew the domain","id":"tk_43"}' || { _fb_done; return 1; }
  _fb_done
}

# He took a to-do answer back: as for a question, it is filed again (the
# asker and root told), the old card withdrawn and the new one posted as an
# action card. Withdrawn or answered here, a to-do's card is withdrawn.
test_bridge_undone_todo_reopens_and_a_todo_closed_here_is_withdrawn() {
  _fb || { _fb_done; return 1; }
  local id w h
  id="$(_todo_as gadget-orch bundle --title "Top up the credit" --action "Add 20 USD" --urgent)"
  w="$(_todo_as gadget-orch bundle --title "Sign the hosting terms")"
  h="$(_todo_as gadget-orch bundle --title "Renew the domain")"
  _tick || { _fb_done; return 1; }
  _batch 1 "[$(_todo_ans "$id" done ia_1)]"
  _tick || { _fb_done; return 1; }
  assert_eq "$(_resolutions bundle "$id" | jq -r .outcome)" done || { _fb_done; return 1; }
  _batch 2 "[$(_todo_ans "$id" undone ia_2)]"
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  local n; n="$(cmd_decide list --json 2>/dev/null | jq -r --arg t "Top up the credit" 'select(.title == $t) | .id')"
  [ -n "$n" ] && [ "$n" != "$id" ] || { echo "not filed again: '$n'"; _fb_done; return 1; }
  assert_eq "$(cmd_decide list --json 2>/dev/null | jq -c --arg n "$n" 'select(.id == $n) | [.todo, .action, .urgent, .reasked_from, .happened]')" \
    "[true,\"Add 20 USD\",true,\"$id\",\"$TODO_HAPPENED\"]" || { _fb_done; return 1; }
  assert_contains "$(_mail_for bundle gadget-orch)" "took back his Focus Flow answer to \"Top up the credit\" (to-do $id; it was: done)" || { _mail_for bundle gadget-orch; _fb_done; return 1; }
  assert_contains "$(_mail_for bundle root)" "UNDONE (gadget-orch's to-do)" || { _fb_done; return 1; }
  assert_eq "$(_deletes_of "$id")" 1 || { _fb_done; return 1; }
  assert_eq "$(_ff_card "$n" | jq -r '[.status, .kind] | join(" ")')" "open action" || { _fb_done; return 1; }
  # withdrawn by its asker, or answered on the CLI: its card goes, once
  CEL_INBOX_ME=gadget-orch cmd_decide withdraw "$w" --why "signed it in the end" >/dev/null 2>&1 || { _fb_done; return 1; }
  CEL_DECIDE_TTY=1 cmd_decide answer "$h" done --by console >/dev/null 2>&1 || { echo "a CLI done was refused"; _fb_done; return 1; }
  _tick || { cat "$T/tick.err"; _fb_done; return 1; }
  for id in "$w" "$h"; do
    assert_eq "$(_deletes_of "$id")" 1 || { echo "not withdrawn once: $id"; _fb_done; return 1; }
    assert_eq "$(_ff_card "$id" | jq -r .status)" withdrawn || { _fb_done; return 1; }
  done
  _tick || { _fb_done; return 1; }
  assert_eq "$(_count '.method == "DELETE"')" 3 || { _fb_done; return 1; }
  _fb_done
}
