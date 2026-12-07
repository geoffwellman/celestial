# shellcheck shell=bash
# Talk's decision, in-flight and note tools (docs/talk.md, "Decisions by
# voice") on tools/dash/talk.mjs itself: a fixture workspace, a clock the
# test moves, and a stand-in `cel` that answers from fixture state and keeps
# every call it is asked to make. The real server, the real `cel decide
# answer --voice` and the real inbox are in tests/dash-talk.test.sh.
source "$CEL_ROOT/lib/common.sh"

# The owner's open decisions in workspace alpha, as `cel decide list --json`
# gives them: alpha builds widget, widget-x and gadget.
TV_CARD='{"id":"1765100000000000001","ts":"2026-12-07T08:00:00+00:00","kind":"decision","to":"owner","asker":"widget-orch","title":"Pick a style","options":[{"label":"flat","tradeoff":"quick","effect":"ships today and looks plain"},{"label":"glossy","tradeoff":"pretty","effect":"takes a day and looks finished"}],"recommended":2,"context":"The beta waits on the launch screens, and they need a style first.","blocks":"the beta","happened":"The launch screens need a style before the beta.","choice":"Flat or glossy for the launch screens?","if_ignored":"The beta slips a day.","prs":[{"ref":"widget#5","url":null}],"workspace":"alpha","urgent":true,"age_secs":7200,"topic":"owner","me":null,"mine":true,"answerable":true}'
TV_DECISIONS="$(jq -c . <<EOF
[
  $TV_CARD,
  {"id":"1765100000000000002","asker":"widget-orch","title":"Keep nightly backups","options":[{"label":"keep"},{"label":"stop"}],"decide_first":true,"workspace":"alpha","age_secs":60,"mine":true,"answerable":true},
  {"id":"1765100000000000003","asker":"widget-orch","title":"Add the payments key","options":[],"todo":true,"happened":"Production payments need the live key, and only the owner holds it.","action":"Paste the live key into the secrets store","workspace":"alpha","age_secs":120,"mine":true,"answerable":true},
  {"id":"1765100000000000004","asker":"widget-x-orch","title":"A widget-x question","options":[{"label":"a"}],"workspace":"alpha","age_secs":60,"mine":true,"answerable":true},
  {"id":"1765100000000000005","asker":"gadget-orch","title":"A gadget question","options":[{"label":"a"}],"workspace":"alpha","age_secs":60,"mine":true,"answerable":true},
  {"id":"1765100000000000006","asker":"widget-orch","title":"Landed widget#4","options":[],"routine":true,"notice":"landed","workspace":"alpha","age_secs":60,"mine":true,"answerable":true},
  {"id":"1765100000000000007","asker":"checkpoint","title":"Label yesterday's calls","options":[{"label":"confirm"}],"prs":[{"ref":"widget#9"}],"workspace":"alpha","age_secs":60,"mine":true,"answerable":true},
  {"id":"1765100000000000008","asker":"widget-orch","title":"Routed to sam","options":[{"label":"a"}],"route":{"role":"qa","product":"widget","people":["sam"]},"workspace":"alpha","age_secs":60,"mine":false,"answerable":false},
  {"id":"1765100000000000009","asker":"root","title":"Routed for widget","options":[{"label":"a"}],"route":{"role":"owner","product":"widget","people":["geoff"]},"me":"geoff","workspace":"alpha","age_secs":60,"mine":true,"answerable":true},
  {"id":"1765100000000000010","asker":"widget-orch","title":"Short labels","options":[{"label":"Go"},{"label":"No"},{"label":"A"},{"label":"1"}],"workspace":"alpha","age_secs":60,"mine":true,"answerable":true}
]
EOF
)"

# <js body> -> what it prints. The body runs in a harness that has:
#   t        the clock (ms), which the body may move
#   grant(b) a talk granted for widget; {test: true} asks for a test talk
#   tool(session, name, args, transcript, heard) the one response to one call,
#            the page's transcript tail and how many lines it heard in all
#   cels     every `cel` call made, as argv arrays
#   out      an object the harness prints as JSON at the end
# TV_FIXTURE (JSON): decisions, items (the backlog), prs (the forge's open
# PRs; null when the forge does not answer), answerFails; TV_REVIEWS: the
# workspace's .cel/solo-reviews.json.
_tv_run() {
  local T rc=0 reviews="${TV_REVIEWS:-}"; T="$(mktemp -d)"
  [ -n "$reviews" ] || reviews='{}'
  mkdir -p "$T/ws/.cel"
  printf 'name: alpha\nproducts:\n  - {name: widget, repos: [widget], lead: true}\n  - {name: widget-x, repos: [wx], lead: true}\n  - {name: gadget, repos: [gadget], lead: true}\n' > "$T/ws/workspace.yaml"
  printf 'talk:\n  provider: fake\n' > "$T/config.yaml"
  printf '%s' "$reviews" > "$T/ws/.cel/solo-reviews.json"
  cat >"$T/h.mjs" <<JS
import { createTalk, TOOLS } from '$CEL_ROOT/tools/dash/talk.mjs';
import { execFile } from 'node:child_process';
const fx = JSON.parse(process.env.TV_FIXTURE || '{}');
const cels = [];
const run = (cmd, args) => new Promise((resolve) => {
  if (cmd.endsWith('/cel')) {
    cels.push(args);
    if (args[0] === 'decide' && args[1] === 'list') return resolve((fx.decisions || []).map((d) => JSON.stringify(d)).join('\n'));
    if (args[0] === 'decide' && args[1] === 'answer') return resolve(fx.answerFails ? null : '');
    if (args[0] === 'backlog' && args[1] === 'list') return resolve(JSON.stringify(fx.items || []));
    if (args[0] === 'backlog' && args[1] === 'show') { const i = (fx.items || []).find((x) => x.id === args[2]); return resolve(i ? JSON.stringify(i) : null); }
    if (args[0] === 'inbox') return resolve('id1');
    return resolve(null);
  }
  execFile(cmd, args, (e, o) => resolve(e ? null : o));
});
let t = Date.parse('2026-12-07T10:00:00Z');
const fake = {
  name: 'fake', label: 'Fake voice', configured: () => true, missingLine: 'no fake key', usdPerMinute: 0.01, rateSource: 'a test', startMs: 60000,
  explainClose: () => null, check: async () => ({ ok: true }),
  grant: async (cfg, minutes) => ({ connect: { url: 'fake://voice', token: 't' }, expiresAt: new Date(t + minutes * 60000).toISOString() }),
};
const talk = createTalk({ run, CEL: () => '/x/cel', CEL_ROOT: '$CEL_ROOT', STATE_DIR: '$T/state', now: () => t,
  workspaces: () => [{ name: 'alpha', wsdir: '$T/ws' }], openPrs: async () => (fx.prs === null ? null : fx.prs || []),
  providers: { gemini: { ...fake, name: 'gemini' }, fake }, configFile: () => '$T/config.yaml' });
const call = async (method, url, body) => {
  let code; let text = '';
  const res = { writeHead(c) { code = c; return this; }, end(b) { text = b || ''; return this; } };
  await talk.handle({ method, url, headers: { 'sec-fetch-site': 'same-origin', 'sec-fetch-mode': 'cors', 'user-agent': 'Mozilla/5.0 Chrome/150' } }, res, async () => body);
  return { code, body: text ? JSON.parse(text) : null };
};
const grant = async (b) => (await call('POST', '/api/talk/grant', { ws: 'alpha', product: 'widget', webdriver: false, activated: true, ...(b || {}) })).body.session;
const tool = async (session, name, args, transcript, heard) => (await call('POST', '/api/talk/tool', { session, transcript: transcript || [], ...(heard === undefined ? {} : { heard }), calls: [{ id: 'c', name, args }] })).body.responses[0].response;
const answers = () => cels.filter((a) => a[0] === 'decide' && a[1] === 'answer');
const out = {};
JS
  printf '%s\nconsole.log(JSON.stringify(out));\n' "$1" >> "$T/h.mjs"
  node "$T/h.mjs" || rc=$?
  rm -rf "$T"
  return "$rc"
}

# a1: a card read whole, every field, in plain English; the list is the
# owner's cards about this product and no other
test_talk_voice_reads_a_decision_card_whole_in_plain_english() {
  local out
  out="$(TV_FIXTURE="{\"decisions\":$TV_DECISIONS}" _tv_run '
const g = await grant();
out.list = await tool(g, "list_decisions", {});
out.card = await tool(g, "read_decision", { id: "1765100000000000001" });
out.first = await tool(g, "read_decision", { id: "1765100000000000002" });
out.todo = await tool(g, "read_decision", { id: "1765100000000000003" });
out.gadget = await tool(g, "read_decision", { id: "1765100000000000005" });
out.other = await tool(g, "list_decisions", { product: "gadget" });
')" || return 1
  assert_eq "$(jq -c '[.list.decisions[] | .id[-2:]]' <<<"$out")" '["01","02","03","07","09","10"]'
  assert_eq "$(jq -c '.list.decisions[] | select(.id == "1765100000000000002") | [.decide_first, .by_voice]' <<<"$out")" '[true,false]'
  assert_eq "$(jq -r .card.read <<<"$out")" "$(cat <<'EOF'
Urgent. A question from widget-orch, asked 2 hours ago: Pick a style.
What happened: The launch screens need a style before the beta.
The choice: Flat or glossy for the launch screens?
Option 1, "flat": ships today and looks plain (the tradeoff: quick).
Option 2, "glossy": takes a day and looks finished (the tradeoff: pretty).
widget-orch recommends option 2, "glossy".
If nobody answers: The beta slips a day.
It holds up: the beta.
More: The beta waits on the launch screens, and they need a style first.
Pull requests: widget#5.
To answer it by voice, he names an option; you read it back and he confirms.
EOF
)"
  # and every field as data
  assert_eq "$(jq -c '.card | [.from, .kind, .urgent, .asked, .choice, .recommended, .if_ignored, .blocks, .prs, .by_voice]' <<<"$out")" \
    '["widget-orch","question",true,"2 hours ago","Flat or glossy for the launch screens?",2,"The beta slips a day.","the beta",["widget#5"],true]'
  assert_eq "$(jq -c '[.card.options[] | [.n, .label, .effect, .tradeoff, .recommended]]' <<<"$out")" \
    '[[1,"flat","ships today and looks plain","quick",false],[2,"glossy","takes a day and looks finished","pretty",true]]'
  # a decide-first card and a to-do say where they are answered instead
  local where="on the dashboard's Decisions screen (/decisions), in Focus Flow or from your shell"
  assert_eq "$(jq -r '.first.read | split("\n") | last' <<<"$out")" \
    "This one is decide-first (backups, secrets and network rules, new personal data or legal wording), so it is never answered by voice: answer it $where."
  assert_contains "$(jq -r .todo.read <<<"$out")" "A to-do from widget-orch"
  assert_contains "$(jq -r .todo.read <<<"$out")" "What to do: Paste the live key into the secrets store."
  assert_eq "$(jq -r .todo.where <<<"$out")" "This is a to-do, not a choice: mark it task, not for me or done $where; a to-do is not answered by voice."
  assert_contains "$(jq -r .gadget.error <<<"$out")" "widget has no open decision 1765100000000000005"
  assert_contains "$(jq -r .other.error <<<"$out")" "This talk is about widget; gadget is not open to it"
}

# a2/a3 on the clock: his yes counts only after the read-back, a read-back
# is good for two minutes, a no spends it, a token records once
test_talk_voice_confirmation_is_his_yes_after_the_read_back_within_two_minutes() {
  local out
  out="$(TV_FIXTURE="{\"decisions\":$TV_DECISIONS}" _tv_run '
const g = await grant();
const d = "1765100000000000001";
const said = [{ who: "owner", text: "Yes, glossy, option two." }];
// a token of the right shape that no read-back gave
out.none = await tool(g, "confirm_answer", { token: "ab".repeat(16) }, said);
let p = await tool(g, "propose_answer", { id: d, option: 2, label: "glossy" }, said);
// his yes said BEFORE the read-back was asked for does not count
out.early = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: p.read_back }]);
// a yes taken back in the same breath is not a yes, and spends the read-back
out.mixed = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: p.read_back }, { who: "owner", text: "Yes - no, wait." }]);
out.afterNo = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: p.read_back }, { who: "owner", text: "Yes." }]);
// past two minutes the read-back is stale
p = await tool(g, "propose_answer", { id: d, option: 2, label: "glossy" }, said);
t += 121000;
out.late = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: p.read_back }, { who: "owner", text: "Yes." }]);
out.lateAnswers = answers().length;
// in time: recorded once, as the owner, by voice, in this talk
p = await tool(g, "propose_answer", { id: d, option: 2, label: "glossy" }, said);
const heard = [...said, { who: "model", text: p.read_back }, { who: "owner", text: "Yes, record it." }];
out.ok = await tool(g, "confirm_answer", { token: p.token }, heard);
out.again = await tool(g, "confirm_answer", { token: p.token }, heard);
out.answers = answers();
out.g = g;
')" || return 1
  assert_contains "$(jq -r .none.error <<<"$out")" "No answer waits for his yes under that token"
  assert_contains "$(jq -r .early.error <<<"$out")" "He has not answered the read-back yet"
  assert_contains "$(jq -r .mixed.error <<<"$out")" 'He did not say yes ("Yes - no, wait.")'
  assert_contains "$(jq -r .afterNo.error <<<"$out")" "No answer waits for his yes"
  assert_contains "$(jq -r .late.error <<<"$out")" "That read-back is over two minutes old, so nothing was recorded"
  assert_eq "$(jq -r .lateAnswers <<<"$out")" "0"
  assert_eq "$(jq -r .ok.read <<<"$out")" 'Recorded: his answer to "Pick a style" is option 2, "glossy", given by voice. widget-orch has been told.'
  assert_contains "$(jq -r .again.error <<<"$out")" "No answer waits for his yes"
  assert_eq "$(jq -c .answers <<<"$out")" \
    "[[\"decide\",\"answer\",\"1765100000000000001\",\"--option\",\"2\",\"--label\",\"glossy\",\"--by\",\"owner\",\"--voice\",\"$(jq -r .g <<<"$out")\"]]"
}

# a3: the yes counts only after the voice's LAST line, and that line must
# name the option by its number and hold its whole label: chatter, a yes to
# something else, then a read-back, is no yes; a short label ("A", "No") is
# no read-back without the number; another option's number is refused; a
# read-back the page no longer sends (a long talk since) is refused
test_talk_voice_the_yes_must_follow_the_last_line_that_reads_the_option_back() {
  local out
  out="$(TV_FIXTURE="{\"decisions\":$TV_DECISIONS}" _tv_run '
const g = await grant();
const d = "1765100000000000001";
const s = "1765100000000000010";
const said = [{ who: "owner", text: "Glossy." }];
let p = await tool(g, "propose_answer", { id: d, option: 2, label: "glossy" }, said);
const rb = { who: "model", text: p.read_back };
out.yesFirst = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: "Shall I go on?" }, { who: "owner", text: "Yes." }, rb]);
out.chatterAfter = await tool(g, "confirm_answer", { token: p.token }, [...said, rb, { who: "owner", text: "Yes." }, { who: "model", text: "Great, glossy it is, option 2." }]);
out.wrongNumber = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: "Your answer is option 3, glossy. Shall I record it?" }, { who: "owner", text: "Yes." }]);
out.twoNumbers = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: "Option 1 or option 2, glossy? Shall I record it?" }, { who: "owner", text: "Yes." }]);
out.halfLabel = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: "Option two, gloss. Shall I record it?" }, { who: "owner", text: "Yes." }]);
// the number may be spoken as a word
out.spoken = await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: "Your answer is option two, glossy. Shall I record it?" }, { who: "owner", text: "Yes." }]);
out.answers = answers().length;
// short labels: "A", "No" and "Go" are in any sentence, so the number decides
p = await tool(g, "propose_answer", { id: s, option: 3, label: "A" }, [{ who: "owner", text: "A." }]);
out.shortNoNumber = await tool(g, "confirm_answer", { token: p.token }, [{ who: "owner", text: "A." }, { who: "model", text: "Got a moment? I will record a go." }, { who: "owner", text: "Yes." }]);
out.shortOther = await tool(g, "confirm_answer", { token: p.token }, [{ who: "owner", text: "A." }, { who: "model", text: "No problem: option 1, A, go." }, { who: "owner", text: "Yes." }]);
out.shortAnswers = answers().length;
out.shortOk = await tool(g, "confirm_answer", { token: p.token }, [{ who: "owner", text: "A." }, { who: "model", text: p.read_back }, { who: "owner", text: "Yes." }]);
// a long talk: the page sends its last lines and how many it heard
p = await tool(g, "propose_answer", { id: d, option: 2, label: "glossy" }, [{ who: "model", text: "Which one?" }, { who: "owner", text: "Glossy." }], 500);
out.long = await tool(g, "confirm_answer", { token: p.token }, [{ who: "owner", text: "Glossy." }, { who: "model", text: p.read_back }, { who: "owner", text: "Yes." }], 502);
p = await tool(g, "propose_answer", { id: d, option: 2, label: "glossy" }, [{ who: "owner", text: "Glossy." }], 600);
out.gone = await tool(g, "confirm_answer", { token: p.token }, Array.from({ length: 8 }, (_, i) => ({ who: i % 2 ? "owner" : "model", text: i % 2 ? "Yes." : p.read_back })), 640);
out.answersAll = answers().map((a) => a.slice(2, 7));
')" || return 1
  local readBack='Your last words did not read back option 2, "glossy" (its number and its whole label): read it back to him, then ask him to confirm.'
  assert_eq "$(jq -r .yesFirst.error <<<"$out")" "He has not answered the read-back yet: ask him to confirm, and wait for his yes."
  assert_eq "$(jq -r .chatterAfter.error <<<"$out")" "He has not answered the read-back yet: ask him to confirm, and wait for his yes."
  assert_eq "$(jq -r .wrongNumber.error <<<"$out")" "$readBack"
  assert_eq "$(jq -r .twoNumbers.error <<<"$out")" "$readBack"
  assert_eq "$(jq -r .halfLabel.error <<<"$out")" "$readBack"
  assert_eq "$(jq -r .spoken.recorded <<<"$out")" "true"
  assert_eq "$(jq -r .answers <<<"$out")" "1"
  assert_contains "$(jq -r .shortNoNumber.error <<<"$out")" 'Your last words did not read back option 3, "A"'
  assert_contains "$(jq -r .shortOther.error <<<"$out")" 'Your last words did not read back option 3, "A"'
  assert_eq "$(jq -r .shortAnswers <<<"$out")" "1"
  assert_eq "$(jq -r .shortOk.recorded <<<"$out")" "true"
  assert_eq "$(jq -r .long.recorded <<<"$out")" "true"
  assert_contains "$(jq -r .gone.error <<<"$out")" "The read-back was too long ago in this talk"
  assert_eq "$(jq -c .answersAll <<<"$out")" \
    '[["1765100000000000001","--option","2","--label","glossy"],["1765100000000000010","--option","3","--label","A"],["1765100000000000001","--option","2","--label","glossy"]]'
}

# a3: what refuses before anything is read back - a test talk, a card of
# another product, one routed to someone else, a label that is not the
# option's (#453), a number with no option - and a routed card answered as
# the login's own person
test_talk_voice_refuses_what_is_not_his_to_answer_by_voice() {
  local out
  out="$(TV_FIXTURE="{\"decisions\":$TV_DECISIONS}" _tv_run '
const g = await grant();
const x = await grant({ test: true });
out.test = await tool(x, "propose_answer", { id: "1765100000000000001", option: 2, label: "glossy" });
out.gadget = await tool(g, "propose_answer", { id: "1765100000000000005", option: 1, label: "a" });
out.routed = await tool(g, "propose_answer", { id: "1765100000000000008", option: 1, label: "a" });
out.notice = await tool(g, "propose_answer", { id: "1765100000000000006", option: 1, label: "a" });
out.label = await tool(g, "propose_answer", { id: "1765100000000000001", option: 1, label: "glossy" });
out.gone = await tool(g, "propose_answer", { id: "1765100000000000001", option: 3, label: "matte" });
out.words = await tool(g, "propose_answer", { id: "1765100000000000001", option: 2 });
const said = [{ who: "owner", text: "The first one." }];
const p = await tool(g, "propose_answer", { id: "1765100000000000009", option: 1, label: "a" }, said);
await tool(g, "confirm_answer", { token: p.token }, [...said, { who: "model", text: p.read_back }, { who: "owner", text: "Yes." }]);
out.answers = answers().map((a) => a.slice(7, 9));
')" || return 1
  assert_eq "$(jq -r .test.error <<<"$out")" "This is a test talk, not the owner's own: only his own talk on the dashboard answers a decision or sends a note. Nothing was recorded or sent."
  assert_eq "$(jq -r .gadget.error <<<"$out")" "Decision 1765100000000000005 is not about widget; this talk answers only widget's."
  assert_contains "$(jq -r .routed.error <<<"$out")" "is routed to qa (sam), not to him"
  assert_contains "$(jq -r .notice.error <<<"$out")" "There is no open decision 1765100000000000006"
  assert_eq "$(jq -r .label.error <<<"$out")" 'The question changed: option 1 of 1765100000000000001 is now "flat", not "glossy". Read the card to him again and let him choose.'
  assert_eq "$(jq -r .gone.error <<<"$out")" 'The question changed: option 3 of 1765100000000000001 is gone, not "matte". Read the card to him again and let him choose.'
  assert_contains "$(jq -r .words.error <<<"$out")" "Name the option he chose"
  # a card routed for widget to this login's person is answered as him
  assert_eq "$(jq -c .answers <<<"$out")" '[["--by","geoff"]]'
}

# a5: what is in flight, from the backlog and the forge: each building or
# built item, its PRs' state, review and CI, and what waits on the owner
test_talk_voice_says_what_is_in_flight_from_the_backlog_and_the_forge() {
  local items prs out
  items='[{"id":"b1","title":"Sign-in","status":"building","builder":"widget-orch","prs":[{"repo":"widget","number":5,"url":null}]},
    {"id":"b2","title":"Export","status":"built","builder":"widget-orch","prs":[{"repo":"widget","number":3,"url":null}]},
    {"id":"b3","title":"Search","status":"building","builder":"widget-orch","prs":[]},
    {"id":"b4","title":"Themes","status":"built","builder":"widget-orch","prs":[{"repo":"widget","number":7,"url":null}]}]'
  prs='[{"repo":"widget","number":5,"title":"Sign-in","reviewDecision":"","isDraft":false,"statusCheckRollup":[{"conclusion":"SUCCESS","status":"COMPLETED"}]},
    {"repo":"widget","number":7,"title":"Themes","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"statusCheckRollup":[{"conclusion":"FAILURE","status":"COMPLETED"},{"status":"IN_PROGRESS"}]},
    {"repo":"gadget","number":1,"title":"Not widget","reviewDecision":"APPROVED","isDraft":false,"statusCheckRollup":[]}]'
  out="$(TV_REVIEWS='{"widget#5":{"verdict":"approved","by":"widget-pr-5-review","head":"abcdef1234567","at":"2026-12-07T09:00:00Z"}}' \
    TV_FIXTURE="{\"decisions\":$TV_DECISIONS,\"items\":$items,\"prs\":$prs}" _tv_run '
const g = await grant();
out.flight = await tool(g, "in_flight", {});
out.asked = cels.find((a) => a[0] === "backlog");
')" || return 1
  assert_eq "$(jq -r .flight.read <<<"$out")" "$(cat <<'EOF'
b1 "Sign-in" is building (builder widget-orch): widget#5 is open, review approved by widget-pr-5-review at abcdef1, CI green.
b2 "Export" is built (builder widget-orch): widget#3 is not open (merged or closed), review unknown, CI unknown.
b3 "Search" is building (builder widget-orch): no pull request yet.
b4 "Themes" is built (builder widget-orch): widget#7 is open, review changes requested, CI failing.
Waiting on him: 6 cards - "Pick a style" (urgent), "Keep nightly backups", "Add the payments key" (a to-do), "Label yesterday's calls", "Routed for widget", "Short labels".
EOF
)"
  assert_eq "$(jq -c .asked <<<"$out")" '["backlog","list","--status","building,built","--product","widget","--workspace","alpha","--json"]'
  assert_eq "$(jq -c '[.flight.items[] | .prs[] | [.pr, .ci]]' <<<"$out")" '[["widget#5","green"],["widget#3","unknown"],["widget#7","failing"]]'
  # the forge not answering is said, never drawn as merged
  out="$(TV_FIXTURE="{\"decisions\":[],\"items\":$items,\"prs\":null}" _tv_run '
const g = await grant();
out.flight = await tool(g, "in_flight", {});
')" || return 1
  assert_contains "$(jq -r .flight.read <<<"$out")" "widget#5 is unknown: the forge did not answer, review unknown, CI unknown."
  assert_contains "$(jq -r .flight.read <<<"$out")" "Nothing waits on him."
}

# a6: a note is one inbox message from the owner, to the lead or the
# builder, at most five a talk and twenty seconds apart; and the voice's
# whole tool set, which holds nothing that lands, merges, closes a PR,
# starts or stops an agent or changes the backlog
test_talk_voice_sends_his_note_once_and_has_no_tool_that_acts() {
  local items out
  items='[{"id":"b2","title":"Export","status":"building","builder":"widget-lane-export","prs":[]}]'
  out="$(TV_FIXTURE="{\"decisions\":[],\"items\":$items}" _tv_run '
const g = await grant();
out.lead = await tool(g, "send_note", { to: "lead", text: "Rank export first." });
out.again = await tool(g, "send_note", { to: "lead", text: "Rank export first." });
out.soon = await tool(g, "send_note", { to: "builder", text: "Ping me when CI is green." });
t += 20000;
out.builder = await tool(g, "send_note", { to: "builder", text: "Ping me when CI is green." });
t += 20000;
out.item = await tool(g, "send_note", { to: "builder", item: "b2", text: "Keep the CSV columns." });
out.nobody = await tool(g, "send_note", { to: "root", text: "Hello." });
out.empty = await tool(g, "send_note", { to: "lead", text: "  " });
for (const n of [4, 5, 6]) { t += 20000; out["n" + n] = await tool(g, "send_note", { to: "lead", text: "Note " + n + "." }); }
const x = await grant({ test: true });
out.test = await tool(x, "send_note", { to: "lead", text: "From a script." });
out.mail = cels.filter((a) => a[0] === "inbox").map((a) => [a[2], a[3], a[5], a[9]]);
out.tools = TOOLS.map((t) => t.name);
out.merge = await tool(g, "merge_pr", { number: 5 });
')" || return 1
  assert_eq "$(jq -r .lead.sent <<<"$out")" "widget-lead"
  assert_contains "$(jq -r .again.error <<<"$out")" "That note already went to widget-lead in this talk; it was not sent twice."
  assert_eq "$(jq -r .soon.error <<<"$out")" "The last note went under 20 seconds ago; nothing was sent. Put it together with him, then send it once."
  assert_eq "$(jq -r .builder.sent <<<"$out")" "widget-orch"
  assert_eq "$(jq -r .item.sent <<<"$out")" "widget-lane-export"
  assert_eq "$(jq -r .nobody.error <<<"$out")" "A note goes to the lead or the builder."
  assert_contains "$(jq -r .empty.error <<<"$out")" "The note is empty"
  assert_eq "$(jq -c '[.n4.sent, .n5.sent, .n6.error]' <<<"$out")" \
    '["widget-lead","widget-lead","This talk has sent its 5 notes; nothing more was sent. For more, he writes to them himself or starts another talk."]'
  assert_contains "$(jq -r .test.error <<<"$out")" "This is a test talk"
  local g; g="$(jq -r '.mail[0][1]' <<<"$out" | sed -n 's/.*(talk \([0-9a-f]*\)).*/\1/p')"
  assert_eq "$(jq -c '.mail[0:3]' <<<"$out")" \
    "[[\"widget-lead\",\"NOTE from the owner, by voice (talk $g): Rank export first.\",\"owner\",\"owner\"],[\"widget-orch\",\"NOTE from the owner, by voice (talk $g): Ping me when CI is green.\",\"owner\",\"owner\"],[\"widget-lane-export\",\"NOTE from the owner, by voice (talk $g): Keep the CSV columns.\",\"owner\",\"owner\"]]"
  assert_eq "$(jq -r '.mail | length' <<<"$out")" "5"
  assert_eq "$(jq -r '.tools | join(" ")' <<<"$out")" \
    "list_backlog show_item list_pages read_page list_open_prs draft_item list_decisions read_decision propose_answer confirm_answer in_flight send_note"
  assert_eq "$(jq -r '[.tools[] | select(test("land|merge|close|start|stop|spawn|kill|add|edit|rank|drop|sign|accept|reject|update|delete"))] | length' <<<"$out")" "0"
  assert_eq "$(jq -r .merge.error <<<"$out")" "There is no tool called merge_pr."
}
