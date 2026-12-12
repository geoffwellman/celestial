# shellcheck shell=bash
# A talk goes on while the owner moves between the dashboard's screens
# (docs/talk.md, "Moving between screens"), in a real headless browser with
# Chrome's fake microphone (tests/lib/dash-talk-browser.mjs): the real dash
# server with Talk on, and the voice provider's stand-in
# (tests/lib/talk-fixture.sh), whose websocket talks, counts the audio it is
# sent, can be cut and takes a resumed session back. The browser is headless,
# so its talks are test talks: kept on the dashboard's side, never mailed.
source "$CEL_ROOT/tests/lib/talk-fixture.sh"

# One talk across the Backlog, Decisions and Factory screens, back and
# forward, and a cut connection: one session on the server, one voice talk
# that keeps talking and listening, one transcript with every line in order.
# The session control is on each screen with its state and End. End, pressed
# on another screen, ends every microphone track and closes the audio
# contexts. A second talk whose page leaves for good (a link out of the app)
# is ended by the page's own closing word, not by the sweep.
test_talk_goes_on_across_screens_and_end_switches_the_microphone_off_in_a_real_browser() {
  # found before the fixture moves HOME: a box's own Chrome is under it
  local chrome out
  chrome="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  if [ -z "$chrome" ]; then
    echo "SKIP: no headless chrome on this box - set CEL_TEST_CHROME" >&2
    # a box with no Chrome skips; CI has one, and a skip there would hide
    # that nothing was tested
    [ -z "${CI:-}" ] && return 0
    return 1
  fi
  _tk_boot
  mkdir -p "$T/shots"
  out="$(CEL_TEST_CHROME="$chrome" node "$CEL_ROOT/tests/lib/dash-talk-browser.mjs" "http://127.0.0.1:$DASH_PORT" "$TK_GOOGLE" "$T/shots")" || { echo "$out"; return 1; }
  echo "talk: $out" >&2
  j() { printf '%s' "$out" | jq -r "$@"; }
  assert_eq "$(j -c .errors)" "[]"
  # the microphone is open while the talk is live
  assert_eq "$(j -c .micLive.tracks)" '["live"]'
  # three other screens, then back and forward: still the one session, the
  # one voice talk on its one connection, talking (its lines) and listening
  # (the audio it was sent) more at every step
  assert_eq "$(j -c '[.screens[0:3][] | .path]')" '["/backlog","/decisions","/"]'
  assert_eq "$(j -c '[.screens[0:3][] | .h1]')" '["Backlog","Decisions","Factory"]'
  assert_eq "$(j .afterHistory.path)" "/decisions"
  assert_eq "$(j -c '[.started, .screens[0:3][], .afterHistory] | map([.sessions, .talks, .connections]) | unique')" '[[1,1,1]]'
  assert_eq "$(j -c '[.started, .screens[0:3][], .afterHistory] | [map(.lines), map(.audio)] | map(. as $a | [range(1; length) | $a[.] > $a[. - 1]] | all)')" '[true,true]'
  # the session control on every one of them: who, the microphone, the state,
  # the way to the Talk screen and End
  assert_eq "$(j -c '[.started, .screens[], .afterHistory] | map([.state, .mic, .end, .toTalk]) | unique')" \
    '[["Listening: talking with widget-lead'"'"'s voice",true,true,"Open Talk /talk?ws=alpha"]]'
  # its connection cut: one line while it reconnects, then the same voice
  # talk on a second connection, the microphone never closed
  assert_eq "$(j .dropped.back)" "true"
  assert_contains "$(j -c .dropped.states)" "The connection to the voice dropped; reconnecting."
  assert_eq "$(j -c '.dropped | [.talks, .connections, .linesAfter > .linesBefore, .mic.tracks]')" '[1,2,true,["live"]]'
  # one transcript: every line the voice said, in order, from the first
  assert_eq "$(j .transcript.first)" "You Owner line 1."
  assert_eq "$(j -c '.transcript | .numbers == [range(1; .count + 1)]')" "true"
  [ "$(j .transcript.count)" -ge "$(j .dropped.linesAfter)" ] || _tk_fail "the transcript lost lines: $(j -c .transcript) after $(j .dropped.linesAfter)"
  # End on the Backlog screen: the control goes, focus lands on the heading,
  # and every track the microphone opened has ended, every context closed
  assert_eq "$(j -c '[.screens[4].path, .ended, .focusAfterEnd]')" '["/backlog",true,true]'
  assert_eq "$(j -c .micEnded.tracks)" '["ended"]'
  assert_eq "$(j -c '.micEnded.contexts | [length > 0, unique]')" '[true,["closed"]]'
  # the second talk's page left by the Classic dashboard link: the server has
  # both talks ended, neither by the sweep, each its own session and transcript
  assert_eq "$(j .left)" "true"
  assert_eq "$(j -c '.talks | map([.ended, .unended, .test]) ')" '[[true,false,true],[true,false,true]]'
  assert_eq "$(ls "$T/state/talk/sessions" | grep -c '\.json$')" "2"
  local f
  for f in $(j '.talks[].file'); do
    assert_contains "$f" "$T/state/talk/tests/"
    assert_contains "$(cat "$f")" "Test: Owner line 1."
    assert_contains "$(cat "$f")" "Voice: Voice line 2."
  done
  # the first talk's transcript on the server runs past the cut connection
  assert_contains "$(cat "$(j '.talks[1].file')")" "line $(j .dropped.linesAfter)."
  # the stand-in saw two voice talks, the first over two connections; Google
  # was asked for two grants and one pick-up, and two talks were counted
  assert_eq "$(j -c '.voice | map(.connections)')" '[2,1]'
  assert_eq "$(wc -l <"$T/google.log" | tr -d ' ')" "3"
  assert_eq "$(jq -sc 'map(select(.kind == "grant")) | length' "$T/state/talk/spend.jsonl")" "2"
  assert_eq "$(jq -c 'select(.to == "widget-lead")' "$T/inbox/alpha.jsonl" 2>/dev/null)" ""
  [ -s "$T/shots/talk-control-backlog.png" ] && [ -s "$T/shots/talk-control-decisions.png" ] || _tk_fail "the session control's screenshots were not taken"
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then cp "$T"/shots/talk-control-*.png "$CEL_DASH_SHOTS"/ 2>/dev/null || true; fi
  _tk_down
}

# A turn in which the voice makes three reads, one after another in messages
# of their own, none waiting for an answer (the Live API's async calls): the
# page holds the replies until the turn has ended and the last read has
# answered, then gives the voice all three at once, so the voice speaks once
# for them, after the last read was asked. The stand-in records each reply the
# page sends, with its time, and the page's own transcript shows the answer.
test_talk_voice_answers_one_turns_reads_together_in_a_real_browser() {
  local chrome out
  chrome="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  if [ -z "$chrome" ]; then
    echo "SKIP: no headless chrome on this box - set CEL_TEST_CHROME" >&2
    [ -z "${CI:-}" ] && return 0
    return 1
  fi
  _tk_boot
  printf reads > "$T/google.mode"
  out="$(CEL_TEST_CHROME="$chrome" node "$CEL_ROOT/tests/lib/dash-talk-reads.mjs" "http://127.0.0.1:$DASH_PORT" "$TK_GOOGLE")" || { echo "$out"; return 1; }
  echo "reads: $out" >&2
  j() { printf '%s' "$out" | jq -r "$@"; }
  assert_eq "$(j -c .errors)" "[]"
  # the three reads were asked, in order
  assert_eq "$(j -c '.calls | map(.id)')" '["r1","r2","r3"]'
  # one reply went back, carrying all three, sent after the last read was asked
  assert_eq "$(j -c '.replies | map(.ids | sort)')" '[["r1","r2","r3"]]'
  assert_eq "$(j -c '.answered')" "3"
  assert_eq "$(j -c '.replies[0].at >= .calls[2].at')" "true"
  # the voice said its one answer, once
  assert_eq "$(j .said)" "1"
  _tk_down
}

# A model that waits for its replies before it ends its turn (the same three
# reads, then the voice waits for the answer): the page does not hold them for
# ever. Once every read has answered and the turn has not ended within the
# bound (voice.ts TURN_END_MS, 1500 ms), the page sends them as one reply anyway,
# so the voice answers once and the talk goes on listening.
test_talk_voice_waiting_model_gets_its_one_batched_reply_within_the_bound_in_a_real_browser() {
  local chrome out
  chrome="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  if [ -z "$chrome" ]; then
    echo "SKIP: no headless chrome on this box - set CEL_TEST_CHROME" >&2
    [ -z "${CI:-}" ] && return 0
    return 1
  fi
  _tk_boot
  printf reads-wait > "$T/google.mode"
  out="$(CEL_TEST_CHROME="$chrome" node "$CEL_ROOT/tests/lib/dash-talk-reads.mjs" "http://127.0.0.1:$DASH_PORT" "$TK_GOOGLE")" || { echo "$out"; return 1; }
  echo "waiting model: $out" >&2
  j() { printf '%s' "$out" | jq -r "$@"; }
  assert_eq "$(j -c .errors)" "[]"
  assert_eq "$(j -c '.calls | map(.id)')" '["r1","r2","r3"]'
  # one batched reply, carrying all three, while the model still waited: the
  # stand-in ends its turn only after the reply, so the page's bound released
  # it. The bound counts from the last answer, which the stand-in cannot see,
  # so this only caps the wait at 10 s after the last read was asked (the
  # server's own answers under load come in between); red waited 30 s, no reply
  assert_eq "$(j -c '.replies | map(.ids | sort)')" '[["r1","r2","r3"]]'
  assert_eq "$(j -c '.answered')" "3"
  assert_eq "$(j -c '.replies[0].at - .calls[2].at | . >= 0 and . <= 10000')" "true"
  assert_eq "$(j .said)" "1"
  # the talk goes on: the owner's audio is still being heard after the reply
  assert_eq "$(j -c '.audioAfter > .replies[0].audio')" "true"
  _tk_down
}
