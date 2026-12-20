# shellcheck shell=bash
# Talk with ChatGPT Realtime as a voice provider (docs/talk.md, "Voices"):
# tools/dash/talk.mjs with the real OpenAI adapter (tools/dash/talk-openai.mjs)
# against a stand-in for OpenAI's client-secret endpoint, which keeps what it
# was asked. Nothing here reaches the network.
source "$CEL_ROOT/lib/common.sh"

TO_KEY="test-openai-key-never-shown-0123456789"

# <js body> -> what it prints as JSON. The body runs in a harness that has:
#   call(method, url, body), grant(b), used(), seen (what the stand-in
#   OpenAI was asked), mails (what `cel inbox send` was given), mode(m) (the
#   stand-in's answer: "ok", "deny" or "broke"), and `out` to fill in.
# TO_ENV is the key the adapter finds (default: TO_KEY; "" for none).
_to_run() {
  local T rc=0; T="$(mktemp -d)"
  export TO_STATE="$T/state"
  export TO_ENV="${TO_ENV-$TO_KEY}"
  mkdir -p "$T/ws" && printf 'name: alpha\nproducts:\n  - {name: widget, repos: [widget], lead: true}\n' > "$T/ws/workspace.yaml"
  printf 'talk:\n%s' "${TO_CONFIG:-}" > "$T/config.yaml"
  cat >"$T/h.mjs" <<JS
import { createTalk } from '$CEL_ROOT/tools/dash/talk.mjs';
import { createGemini } from '$CEL_ROOT/tools/dash/talk-gemini.mjs';
import { createOpenAI } from '$CEL_ROOT/tools/dash/talk-openai.mjs';
import { createServer } from 'node:http';
import { execFile } from 'node:child_process';
const seen = [];
let answer = 'ok';
const mode = (m) => { answer = m; };
const stand = createServer((req, res) => {
  let b = '';
  req.on('data', (d) => { b += d; });
  req.on('end', () => {
    seen.push({ method: req.method, path: req.url, auth: req.headers.authorization, body: b ? JSON.parse(b) : null });
    if (req.url.startsWith('/v1beta/auth_tokens')) return res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ name: 'auth_tokens/stand-in' }));
    if (answer === 'deny') return res.writeHead(401, { 'content-type': 'application/json' }).end(JSON.stringify({ error: { code: 'invalid_api_key', message: 'Incorrect API key provided' } }));
    if (answer === 'rate') return res.writeHead(429, { 'content-type': 'application/json' }).end(JSON.stringify({ error: { code: 'rate_limit_exceeded', message: 'Rate limit reached for gpt-realtime' } }));
    if (answer === 'quota') return res.writeHead(429, { 'content-type': 'application/json' }).end(JSON.stringify({ error: { code: 'insufficient_quota', message: 'You exceeded your current quota' } }));
    res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ value: 'ek_stand-in-secret', expires_at: 1 }));
  });
});
await new Promise((r) => { stand.listen(0, '127.0.0.1', r); });
const base = 'http://127.0.0.1:' + stand.address().port;
const mails = [];
const run = (cmd, args) => new Promise((resolve) => {
  if (cmd.endsWith('/cel')) { if (args[0] === 'inbox') mails.push(args[3]); return resolve(args[0] === 'inbox' ? 'id' + mails.length : '[]'); }
  execFile(cmd, args, (e, o) => resolve(e ? null : o));
});
const openai = createOpenAI({ key: () => process.env.TO_ENV, base: () => base });
const gemini = createGemini({ key: () => 'g-key', base: () => base });
const talk = createTalk({ run, visibleCards: async (list) => list, withheldPr: async () => false, CEL: () => '/x/cel', CEL_ROOT: '$CEL_ROOT', STATE_DIR: '$T/state',
  workspaces: () => [{ name: 'alpha', wsdir: '$T/ws' }], openPrs: async () => [], providers: { gemini, openai }, configFile: () => '$T/config.yaml' });
const call = async (method, url, body) => {
  let code; let text = '';
  const res = { writeHead(c) { code = c; return this; }, end(b) { text = b || ''; return this; } };
  await talk.handle({ method, url, headers: { 'sec-fetch-site': 'same-origin', 'sec-fetch-mode': 'cors', 'user-agent': 'Mozilla/5.0 Chrome/150' } }, res, async () => body);
  return { code, text, body: text ? JSON.parse(text) : null };
};
const grant = (extra = {}) => call('POST', '/api/talk/grant', { ws: 'alpha', product: 'widget', webdriver: false, activated: true, ...extra });
const used = async () => (await call('GET', '/api/talk/status')).body.budget.used;
const out = {};
JS
  printf '%s\nstand.close();\nconsole.log(JSON.stringify(out));\n' "$1" >> "$T/h.mjs"
  node "$T/h.mjs" || rc=$?
  rm -rf "$T"
  return "$rc"
}

test_talk_a_session_can_be_started_with_chatgpt_realtime() {
  local out
  out="$(_to_run '
const g = await grant({ provider: "openai" });
const s = seen[0];
const sess = s.body.session;
out.grant = [g.code, g.body.provider, g.body.label, g.body.connect.token, g.body.connect.calls, g.body.connect.model];
out.url = g.body.connect.url.replace(/:[0-9]+/, ":PORT");
out.asked = [seen.length, s.method, s.path, sess.type, sess.model, sess.audio.output.voice, sess.audio.input.transcription.model];
out.prompt = sess.instructions.includes("the lead of the product \"widget\"");
out.tools = [sess.tools.length, sess.tools[0].type, sess.tools[0].name, sess.tools.map((x) => x.name).includes("hand_off"), sess.tools.map((x) => x.name).includes("show_screen")];
out.secretLife = s.body.expires_after;
')"
  assert_eq "$(jq -c .grant <<<"$out")" '[200,"openai","ChatGPT Realtime","ek_stand-in-secret","blocking","gpt-realtime-2.1"]'
  assert_eq "$(jq -r .url <<<"$out")" "ws://127.0.0.1:PORT/v1/realtime?model=gpt-realtime-2.1"
  assert_eq "$(jq -c .asked <<<"$out")" '[1,"POST","/v1/realtime/client_secrets","realtime","gpt-realtime-2.1","marin","gpt-4o-mini-transcribe"]'
  assert_eq "$(jq -r .prompt <<<"$out")" "true"
  assert_eq "$(jq -c .tools <<<"$out")" '[14,"function","list_backlog",true,true]'
  assert_eq "$(jq -c .secretLife <<<"$out")" '{"anchor":"created_at","seconds":60}'
}

# The same hand-off to the lead as every other voice: a talk with ChatGPT
# Realtime that drafts an item and ends mails the lead its transcript.
test_talk_with_chatgpt_realtime_ends_in_the_same_lead_handoff() {
  local out
  out="$(_to_run '
const g = await grant({ provider: "openai" });
const id = g.body.session;
const d = await call("POST", "/api/talk/tool", { ws: "alpha", session: id, calls: [{ id: "c1", name: "draft_item", args: { title: "Export the list to CSV", why: "sharing the list" } }] });
const e = await call("POST", "/api/talk/end", { ws: "alpha", session: id, transcript: [{ who: "owner", text: "Please add export to CSV." }] });
const s = await call("GET", "/api/talk/session?ws=alpha&id=" + id);
out.dcode = [d.code, d.text];
out.drafted = d.body.drafts.length;
out.end = [e.code, g.body.provider, e.body.test];
out.mailed = mails.filter((m) => m.startsWith("TALK " + id + ":")).length;
out.mentions = [mails[0].startsWith("TALK " + id + ":"), mails[0].includes("Please add export to CSV."), mails[0].includes("Export the list to CSV")];
')"
  assert_eq "$(jq -r .drafted <<<"$out")" "1"
  assert_eq "$(jq -c .end <<<"$out")" '[200,"openai",false]'
  assert_eq "$(jq -r .mailed <<<"$out")" "1"
  assert_eq "$(jq -c .mentions <<<"$out")" "[true,true,true]"
}

test_talk_the_openai_key_never_reaches_the_browser() {
  local out
  out="$(_to_run '
const g = await grant({ provider: "openai" });
const id = g.body.session;
await call("POST", "/api/talk/tool", { ws: "alpha", session: id, calls: [{ id: "c1", name: "list_backlog", args: {} }] });
const everything = [g.text, (await call("GET", "/api/talk/status")).text, (await call("GET", "/api/talk/session?ws=alpha&id=" + id)).text,
  (await call("POST", "/api/talk/end", { ws: "alpha", session: id, transcript: [] })).text];
out.leaked = everything.some((x) => x.includes(process.env.TO_ENV));
out.grantKeys = Object.keys(g.body.connect).sort();
// a refused key is not echoed back either
mode("deny");
const bad = await grant({ provider: "openai" });
out.keyTo = seen.map((s) => s.auth);
out.refused = [bad.code, bad.text.includes("'"$TO_KEY"'"), bad.body.line];
')"
  assert_eq "$(jq -r .leaked <<<"$out")" "false"
  # the key went to OpenAI, in a header, and nowhere else
  assert_eq "$(jq -c .keyTo <<<"$out")" "[\"Bearer $TO_KEY\",\"Bearer $TO_KEY\"]"
  assert_eq "$(jq -c .grantKeys <<<"$out")" '["calls","model","token","url"]'
  assert_eq "$(jq -c '.refused[0:2]' <<<"$out")" "[502,false]"
  assert_contains "$(jq -r '.refused[2]' <<<"$out")" "OPENAI_API_KEY"
}

# a3: the same monthly cap, counted at the rate the adapter states
test_talk_chatgpt_realtime_minutes_count_toward_the_same_cap() {
  local out
  out="$(_to_run '
const a = await grant({ provider: "openai" });
out.openai = [a.body.budget.rate, a.body.budget.rate_source.startsWith("https://platform.openai.com/docs/pricing"), a.body.budget.session_usd, await used()];
const b = await grant({ provider: "gemini" });
out.gemini = [b.body.budget.rate, b.body.budget.rate_source.includes("ai.google.dev"), await used()];
// the box default is untouched by one talk'"'"'s pick
const c = await grant({});
out.default = [c.body.provider, c.body.budget.rate];
')"
  assert_eq "$(jq -c .openai <<<"$out")" '[0.1,true,1,1]'
  assert_eq "$(jq -c .gemini <<<"$out")" '[0.023,true,1.23]'
  assert_eq "$(jq -c .default <<<"$out")" '["gemini",0.023]'
  out="$(TO_CONFIG=$'  monthly_cap_usd: 1.2\n' _to_run '
const a = await grant({ provider: "openai" });
const b = await grant({ provider: "gemini" });
const c = await grant({ provider: "openai" });
out.codes = [a.code, b.code, c.code];
out.line = c.body.line;
out.used = await used();
')"
  assert_eq "$(jq -c .codes <<<"$out")" '[200,402,402]'
  assert_contains "$(jq -r .line <<<"$out")" "voice spend is USD 1.00 of its USD 1.20 cap"
}

test_talk_chatgpt_realtime_is_picked_per_session_and_the_box_model_is_not_borrowed() {
  local out
  out="$(TO_CONFIG=$'  model: gemini-3.1-flash-live-preview\n  voice: Puck\n  usd_per_minute: 0.5\n' _to_run '
const a = await grant({ provider: "openai" });
const s = seen[0].body.session;
out.picked = [s.model, s.audio.output.voice, a.body.budget.rate];
const bad = await grant({ provider: "nobody" });
out.unknown = [bad.code, bad.body.line];
const worse = await grant({ provider: { x: 1 } });
out.odd = worse.code;
const st = (await call("GET", "/api/talk/status")).body;
out.voices = st.voices;
out.default = st.provider;
')"
  # the config names gemini, so its model, voice and rate are gemini'"'"'s alone
  assert_eq "$(jq -c .picked <<<"$out")" '["gpt-realtime-2.1","marin",0.1]'
  assert_eq "$(jq -c .unknown <<<"$out")" '[400,"There is no voice \"nobody\"."]'
  assert_eq "$(jq -r .odd <<<"$out")" "400"
  assert_eq "$(jq -c '.voices | map({name: .name, label: .label, configured: .configured})' <<<"$out")" '[{"name":"gemini","label":"Gemini Live","configured":true},{"name":"openai","label":"ChatGPT Realtime","configured":true}]'
  assert_eq "$(jq -r .default <<<"$out")" "gemini"
  # and when the config names openai, its own model, voice and rate apply
  out="$(TO_CONFIG=$'  provider: openai\n  model: gpt-realtime-mini\n  voice: cedar\n  usd_per_minute: 0.12\n' _to_run '
const a = await grant({});
const s = seen[0].body.session;
out.own = [a.body.provider, s.model, s.audio.output.voice, a.body.budget.rate, a.body.budget.rate_source];
')"
  assert_eq "$(jq -c .own <<<"$out")" '["openai","gpt-realtime-mini","cedar",0.12,"talk.usd_per_minute in the box config"]'
}

test_talk_chatgpt_realtime_without_a_key_or_credit_says_what_to_do() {
  local out
  out="$(TO_ENV="" _to_run '
const g = await grant({ provider: "openai" });
out.nokey = [g.code, g.body.line, seen.length, await used()];
const st = (await call("GET", "/api/talk/status")).body;
out.voices = st.voices.map((v) => [v.name, v.configured]);
')"
  assert_eq "$(jq -c '.nokey[0], .nokey[2], .nokey[3]' <<<"$out" | tr '\n' ' ')" "503 0 0 "
  assert_contains "$(jq -r '.nokey[1]' <<<"$out")" "OPENAI_API_KEY=... in a workspace's env.local"
  assert_eq "$(jq -c .voices <<<"$out")" '[["gemini",true],["openai",false]]'
  out="$(_to_run '
mode("quota");
const g = await grant({ provider: "openai" });
out.quota = [g.code, g.body.line, await used()];
')"
  assert_eq "$(jq -r '.quota[0]' <<<"$out")" "502"
  assert_contains "$(jq -r '.quota[1]' <<<"$out")" "no credit left"
  # a grant OpenAI refused is refunded
  assert_eq "$(jq -r '.quota[2]' <<<"$out")" "0"
}

# a close is explained in the words of the voice the talk was granted with,
# not the box's default: a gemini box, an openai talk
test_talk_a_close_is_explained_by_the_voice_the_talk_was_started_with() {
  local out
  out="$(_to_run '
const g = await grant({ provider: "openai" });
const e = await call("POST", "/api/talk/end", { ws: "alpha", session: g.body.session, transcript: [], close: { code: 1008, reason: "bad key" } });
out.line = e.body.line;
')"
  assert_contains "$(jq -r .line <<<"$out")" "OpenAI refused the key"
  assert_contains "$(jq -r .line <<<"$out")" "OPENAI_API_KEY"
}

# a rate limit is not a spent balance: the owner is told to wait, not to add credit
test_talk_openai_rate_limit_says_wait_and_a_spent_balance_says_add_credit() {
  local out
  out="$(_to_run '
mode("rate");
const g = await grant({ provider: "openai" });
out.rate = [g.code, g.body.line, await used()];
mode("quota");
const q = await grant({ provider: "openai" });
out.quota = [q.code, q.body.line];
const e = await call("POST", "/api/talk/end", { ws: "alpha", session: (await (async () => { mode("ok"); return grant({ provider: "openai" }); })()).body.session, transcript: [], close: { code: 1011, reason: "rate_limit_exceeded" } });
out.close = e.body.line;
')"
  assert_contains "$(jq -r '.rate[1]' <<<"$out")" "rate-limiting this key; wait a minute and try again"
  case "$(jq -r '.rate[1]' <<<"$out")" in *credit*) printf 'a rate limit must not talk of credit\n' >&2; return 1 ;; esac
  assert_eq "$(jq -r '.rate[2]' <<<"$out")" "0"
  assert_contains "$(jq -r '.quota[1]' <<<"$out")" "no credit left"
  assert_contains "$(jq -r '.close' <<<"$out")" "rate-limiting this key"
}

# the status carries each voice's own spend line (rate and source) and its own
# last connection check, so the screen shows the voice that is picked
test_talk_status_gives_each_voice_its_own_rate_source_and_check() {
  local out
  out="$(_to_run '
const before = (await call("GET", "/api/talk/status")).body;
out.rates = before.voices.map((v) => [v.name, v.budget.rate, v.budget.session_usd, v.budget.rate_source.slice(0, 24)]);
out.same = before.voices.every((v) => v.budget.used === before.budget.used && v.budget.cap === before.budget.cap);
// a check of the openai voice opens a real session (the stand-in answers the mint only, so it fails)
const k = await call("POST", "/api/talk/check", { provider: "openai" });
const st = (await call("GET", "/api/talk/status")).body;
out.checks = st.voices.map((v) => [v.name, v.check ? v.check.provider : null]);
out.default = st.check;
out.checked = k.body.provider;
')"
  assert_eq "$(jq -c '.rates' <<<"$out")" '[["gemini",0.023,0.23,"https://ai.google.dev/ge"],["openai",0.1,1,"https://platform.openai."]]'
  assert_eq "$(jq -r .same <<<"$out")" "true"
  assert_eq "$(jq -c .checks <<<"$out")" '[["gemini",null],["openai","openai"]]'
  assert_eq "$(jq -c .default <<<"$out")" "null"
}

# the old single check.json held the DEFAULT voice's check: it is read as a
# voice's own only when it says it is that voice's
test_talk_a_legacy_check_file_is_read_only_as_the_voice_it_names() {
  local out
  out="$(_to_run '
import { mkdirSync, writeFileSync } from "node:fs";
mkdirSync(process.env.TO_STATE + "/talk", { recursive: true });
writeFileSync(process.env.TO_STATE + "/talk/check.json", JSON.stringify({ at: "2026-12-01T00:00:00.000Z", provider: "openai", ok: true, reply: "old" }));
const st = (await call("GET", "/api/talk/status")).body;
out.checks = st.voices.map((v) => [v.name, v.check ? v.check.provider : null]);
out.box = st.check;
')"
  assert_eq "$(jq -c .checks <<<"$out")" '[["gemini",null],["openai","openai"]]'
}
