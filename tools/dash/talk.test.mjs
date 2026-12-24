// The talk's server half (talk.mjs), driven through its own tools and end route with a stand-in `cel`: nothing is
// sent to a real agent, and no voice session is opened. b242: a cancelled request is never sent; a PR's state is what the
// forge says (merged, closed, open or unknown); the answer of a tool says what became of a request; and a follow-up that
// tells the agent of a cancel is sent once, is told only when it went, and is retried at the end of the talk.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createTalk } from './talk.mjs';

const T0 = Date.parse('2026-12-17T08:40:00.000Z');
const iso = (t) => new Date(t).toISOString();
const T_CANCEL = 'Hand over the sync research task to the research agent';
const T_NEW = 'Hand over the sync research task with examples and diagrams';
const HEARD = (title) => ({
  lines: [{ who: 'model', text: `Here is what I will send core: ${title}. Shall I send it now?` }, { who: 'owner', text: 'Sure.' }],
  count: 2,
});
const MERGED = { state: 'merged', merged_at: '2026-12-18T10:00:00Z' };

// one workspace of one product, a talk held in it, and the stand-in cel: every mail it is given is kept (a failed send too)
const setup = ({ openRows = [], views = {}, items = [], prView, prDeadlineMs, openNull = false, configured = true, grant = null } = {}) => {
  const root = mkdtempSync(join(tmpdir(), 'talk-test-'));
  const wsdir = join(root, 'alpha');
  mkdirSync(join(wsdir, '.cel', 'products', 'widget', 'core', 'talks'), { recursive: true });
  mkdirSync(join(wsdir, '.cel', 'products', 'widget', 'lead', 'talks'), { recursive: true });
  writeFileSync(join(wsdir, 'workspace.yaml'), 'products: []\n');
  const mail = [];
  // control.fail: a mail matching it does not go (null is its answer); control.hold: the next mail matching it waits
  const control = { fail: null, hold: null };
  const holdOn = (match) => {
    let release;
    const gate = new Promise((done) => { release = done; });
    control.hold = { match, gate };
    return release;
  };
  const run = async (cmd, args) => {
    if (cmd === 'yq') return JSON.stringify([{ name: 'widget', repos: ['widget'], lead: true }]);
    if (cmd === 'bash') return args[args.length - 1];
    if (args[0] === 'inbox' && args[1] === 'send') {
      const text = args[3];
      mail.push({ to: args[2], text, from: args[args.indexOf('--from') + 1] });
      if (control.hold && control.hold.match.test(text)) {
        const h = control.hold;
        control.hold = null;
        await h.gate;
      }
      if (control.fail && control.fail.test(text)) return null;
      return 'sent';
    }
    if (args[0] === 'backlog' && args[1] === 'list') return JSON.stringify(items);
    if (args[0] === 'decide') return '';
    return null;
  };
  const talk = createTalk({
    run, CEL: () => 'cel', CEL_ROOT: root, STATE_DIR: join(root, 'state'),
    workspaces: () => [{ name: 'alpha', wsdir, path: wsdir }],
    openPrs: async () => (openNull ? null : openRows),
    prView: prView ?? (async (_ws, _repo, number) => views[number] ?? null),
    prDeadlineMs,
    visibleCards: async (list) => list,
    withheldPr: async () => false,
    pipelines: { owners: async () => false, start: async () => [500, ''] },
    providers: { gemini: { name: 'gemini', label: 'Gemini', defaultModel: 'm', defaultVoice: 'v', usdPerMinute: 0.02, rateSource: 'test', configured: () => configured, ...(grant ? { grant } : {}), missingLine: 'Talk needs a key.', startMs: 60000, explainClose: () => null } },
    configFile: () => join(root, 'missing.yaml'),
    now: () => T0,
  });
  // a talk this server granted: its record on disk, as the grant leaves it
  const open = (to) => {
    const id = 'a1b2c3d4';
    mkdirSync(join(root, 'state', 'talk', 'sessions'), { recursive: true });
    const s = {
      id, ws: 'alpha', product: 'widget', repos: ['widget'], to, provider: 'gemini', model: 'm', voice: 'v', who: 'owner',
      at: iso(T0), minutes: 10, usd: 0.2, expires: iso(T0 + 600000), startBy: iso(T0 + 60000), drafts: [],
    };
    writeFileSync(join(root, 'state', 'talk', 'sessions', `${id}.json`), JSON.stringify(s));
    return s;
  };
  const current = (s) => JSON.parse(readFileSync(join(root, 'state', 'talk', 'sessions', `${s.id}.json`), 'utf8'));
  // the stored record edited the way a dead sender would leave it
  const put = (s, fn) => {
    const x = current(s);
    fn(x);
    writeFileSync(join(root, 'state', 'talk', 'sessions', `${s.id}.json`), JSON.stringify(x));
  };
  // the page ends the talk with what it heard; the end hand-off is the message to the agent's mailbox
  const end = async (s, lines) => {
    let body = '';
    const res = { writeHead() { return this; }, end(t) { body = t; } };
    const req = { method: 'POST', url: '/api/talk/end', headers: {} };
    await talk.handle(req, res, async () => ({ session: s.id, ws: 'alpha', transcript: lines }));
    const dir = join(wsdir, '.cel', 'products', 'widget', s.to === 'core' ? 'core' : 'lead', 'talks');
    const file = join(dir, readdirSync(dir).find((f) => f.endsWith(`${s.id}.md`)));
    return { reply: JSON.parse(body), file, head: () => mail.filter((m) => m.from === 'talk').map((m) => m.text)[0].split('\nTranscript (kept at')[0] };
  };
  const until = async (ok, ms = 3000) => {
    const t = Date.now();
    while (!ok()) {
      if (Date.now() - t > ms) throw new Error('timed out waiting');
      await new Promise((done) => { setTimeout(done, 5); });
    }
  };
  const followUps = () => mail.filter((m) => m.text.startsWith('FOLLOW-UP'));
  return { talk, mail, control, holdOn, followUps, until, open, current, put, end, tool: (s, name, args, heard) => talk.tool(current(s), name, args, heard) };
};

// a request handed off during the talk and then in the agent's hands: the setup most of the cancel tests start from
const sentLive = async (f, s, title = T_NEW) => {
  await f.tool(s, 'draft_request', { title, why: 'Sent live.' });
  assert.equal((await f.tool(s, 'hand_off', { draft: 1 }, HEARD(title))).sent, 'core');
};

test('a talk that could not start is marked refused with its reason, so the page never reads it as no answer', async () => {
  const start = async (f) => {
    const got = {};
    const res = { writeHead(code, headers) { got.code = code; got.outcome = headers['x-cel-outcome']; return this; }, end(t) { got.line = JSON.parse(t).line; } };
    await f.talk.handle({ method: 'POST', url: '/api/talk/grant', headers: {} }, res, async () => ({ ws: 'alpha', product: 'widget' }));
    return got;
  };
  assert.deepEqual(await start(setup({ configured: false })), { code: 503, outcome: 'refused', line: 'Talk needs a key.' });
  const bad = Object.assign(new Error('Google refused the key.'), { code: 502 });
  assert.deepEqual(await start(setup({ grant: async () => { throw bad; } })), { code: 502, outcome: 'refused', line: 'Google refused the key.' });
});

test('a1 replay of 17 Dec: a request the owner cancelled is not sent when the talk ends, and the talk shows it cancelled', async () => {
  const f = setup();
  const s = f.open('core');
  // the voice notes the first request; he has not said yes, and the voice says it will cancel it
  assert.equal((await f.tool(s, 'draft_request', { title: T_CANCEL, why: 'Research on sync patterns.' })).drafted, 1);
  const cancel = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(cancel.cancelled, 1, 'the cancel took effect');
  assert.equal(cancel.sent, false);
  assert.match(cancel.read, /not sent, now or when the talk ends/);
  // the second version, with the details he asked for, goes on his yes
  assert.equal((await f.tool(s, 'draft_request', { title: T_NEW, why: 'With examples and diagrams.' })).drafted, 2);
  const sentDuring = await f.tool(s, 'hand_off', { draft: 2 }, { lines: [{ who: 'model', text: `Here is what I will send core: ${T_NEW}. Shall I send it now?` }, { who: 'owner', text: 'Sure.' }], count: 2 });
  assert.equal(sentDuring.sent, 'core');
  // the talk ends: the end hand-off carries what is not sent, and not the cancelled request
  const end = await f.end(s, [{ who: 'owner', text: 'Hand it over.' }, { who: 'model', text: 'Sent.' }]);
  const head = end.head();
  assert.ok(!head.includes(`1. ${T_CANCEL}`), 'the cancelled request is not in the end-of-talk message');
  assert.ok(head.includes(`2. ${T_NEW}`), 'the request that was sent during the talk is still listed as sent');
  assert.equal(f.mail.filter((m) => m.from === 'owner').length, 1, 'only the yes to the second request went during the talk');
  assert.ok(readFileSync(end.file, 'utf8').includes('Cancelled by the owner during the talk'));
});

test('a1 a request replaced by a new version is not sent at the end, and the talk shows it replaced', async () => {
  const f = setup();
  const s = f.open('core');
  assert.equal((await f.tool(s, 'draft_request', { title: T_CANCEL, why: 'First try.' })).drafted, 1);
  const replaced = await f.tool(s, 'draft_request', { title: T_NEW, why: 'The new version.', replaces: 1 });
  assert.equal(replaced.replaced, 1, 'the earlier request is replaced');
  assert.match(replaced.read, /replaced by request 2/);
  const end = await f.end(s, [{ who: 'owner', text: 'Use the new one.' }]);
  const head = end.head();
  assert.ok(!head.includes(`1. ${T_CANCEL}`), 'the replaced request is not sent');
  assert.ok(head.includes(`2. ${T_NEW}`), 'the new version is what goes at the end');
  assert.match(readFileSync(end.file, 'utf8'), /Replaced by request 2 during the talk/);
});

test('a1 a request already sent during the talk cannot be unsent: the agent gets one follow-up, and the answer says so', async () => {
  const f = setup();
  const s = f.open('core');
  await sentLive(f, s);
  const cancel = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(cancel.cancelled, 1);
  assert.equal(cancel.sent, true);
  assert.equal(cancel.follow_up, 'sent');
  assert.match(cancel.read, /cannot be unsent/);
  assert.equal(f.followUps().length, 1, 'one follow-up to core');
  assert.equal(f.followUps()[0].to, 'root');
  assert.match(f.followUps()[0].text, /cancelled/);
  // asked again, it is not told twice
  const again = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(again.follow_up, 'already sent');
  assert.equal(f.followUps().length, 1);
  const end = await f.end(s, [{ who: 'owner', text: 'Cancel it.' }]);
  assert.ok(end.head().includes(`1. ${T_NEW} (cancelled by him after it went, and a follow-up told you)`), end.head());
});

test('a1 a cancel after the talk ended changes nothing: a request that went at the end is said to be with the agent', async () => {
  const f = setup();
  const s = f.open('core');
  await f.tool(s, 'draft_request', { title: T_CANCEL, why: 'Open at the end.' });
  await f.end(s, [{ who: 'owner', text: 'That is all.' }]);
  const mailBefore = f.mail.length;
  const late = await f.tool(f.current(s), 'cancel_draft', { draft: 1 });
  assert.match(late.error, /went to core when the talk ended, so it cannot be cancelled now/);
  assert.equal(f.mail.length, mailBefore, 'no follow-up or other mail is sent by a late cancel');
});

test('a1 a cancelled request cannot be handed off afterwards', async () => {
  const f = setup();
  const s = f.open('core');
  await f.tool(s, 'draft_request', { title: T_CANCEL, why: 'Cancelled first.' });
  await f.tool(s, 'cancel_draft', { draft: 1 });
  const late = await f.tool(s, 'hand_off', { draft: 1 }, HEARD(T_CANCEL));
  assert.match(late.error, /was cancelled, so it is not sent/);
  assert.equal(f.mail.filter((m) => m.from === 'owner').length, 0);
});

test('h1 a stale claim left by a hand-off that died mid-send is cancellable, and the end of the talk does not send it', async () => {
  const f = setup();
  const s = f.open('core');
  await f.tool(s, 'draft_request', { title: T_CANCEL, why: 'It died mid-send.' });
  f.put(s, (x) => { x.drafts[0].sending = iso(T0 - 600000); });
  const cancel = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(cancel.cancelled, 1, cancel.error);
  const end = await f.end(s, [{ who: 'owner', text: 'That is all.' }]);
  assert.ok(!end.head().includes(`1. ${T_CANCEL}`), 'a cancelled claim is not sent at the end');
  assert.equal(f.followUps().length, 1, 'the agent is told once: the claim may have landed');
});

test('h1 a cancel while a hand-off is on its way records the wish: the send that lands gets the follow-up, and the end does not resend it', async () => {
  const f = setup();
  const s = f.open('core');
  await f.tool(s, 'draft_request', { title: T_NEW, why: 'In flight.' });
  const release = f.holdOn(new RegExp(T_NEW));
  const flight = f.tool(s, 'hand_off', { draft: 1 }, HEARD(T_NEW));
  await f.until(() => f.mail.some((m) => m.from === 'owner' && m.text.includes(T_NEW)));
  const cancel = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(cancel.cancelled, 1, cancel.error);
  assert.equal(cancel.on_its_way, true);
  release();
  assert.equal((await flight).sent, 'core');
  assert.equal(f.followUps().length, 1, 'the send that landed gets the follow-up');
  const end = await f.end(s, [{ who: 'owner', text: 'Done.' }]);
  assert.ok(end.head().includes('Requests not yet sent:\nNone.'), end.head());
});

for (const goes of [true, false]) {
  test(`h1 a cancel while a hand-off is on its way, then a restart: the end never carries the request, and ${goes ? 'the agent gets the follow-up' : 'the end message carries the cancellation'}`, async () => {
    const f = setup();
    const s = f.open('core');
    await f.tool(s, 'draft_request', { title: T_CANCEL, why: 'It died after the cancel.' });
    f.put(s, (x) => { x.drafts[0].sending = iso(T0); });
    const cancel = await f.tool(s, 'cancel_draft', { draft: 1 });
    assert.equal(cancel.on_its_way, true, cancel.error);
    // the restart: nobody is left to finish that send, and its claim is long dead when the talk ends
    f.put(s, (x) => { x.drafts[0].sending = iso(T0 - 600000); });
    if (!goes) f.control.fail = /^FOLLOW-UP/;
    const end = await f.end(s, [{ who: 'owner', text: 'That is all.' }]);
    assert.equal(f.followUps().length, 1);
    assert.ok(!end.head().includes('Perhaps already with you'), end.head());
    assert.match(end.head(), /Requests( not yet sent)?:\nNone\./);
    assert.equal(/do not act/i.test(end.head()), !goes, end.head());
  });
}

test('h1 cancelled twice, a request that may have gone is never said to be not sent, whether its follow-up went or not', async () => {
  for (const goes of [true, false]) {
    const f = setup();
    const s = f.open('core');
    await f.tool(s, 'draft_request', { title: T_CANCEL, why: 'It died mid-send.' });
    f.put(s, (x) => { x.drafts[0].sending = iso(T0 - 600000); });
    if (!goes) f.control.fail = /^FOLLOW-UP/;
    const first = await f.tool(s, 'cancel_draft', { draft: 1 });
    assert.equal(first.follow_up, goes ? 'sent' : 'failed');
    f.control.fail = null;
    const again = await f.tool(s, 'cancel_draft', { draft: 1 });
    assert.equal(again.sent, true, again.read);
    assert.doesNotMatch(again.read, /not sent/);
    assert.match(again.read, /may already have gone/);
    // one that failed is tried again; one that went is not repeated
    assert.equal(again.follow_up, goes ? 'already sent' : 'sent');
    assert.equal(f.followUps().length, goes ? 1 : 2);
  }
});

test('h2 two cancels of one sent request at once send one follow-up', async () => {
  const f = setup();
  const s = f.open('core');
  await sentLive(f, s);
  const release = f.holdOn(/^FOLLOW-UP/);
  const first = f.tool(s, 'cancel_draft', { draft: 1 });
  await f.until(() => f.followUps().length === 1);
  const second = await f.tool(s, 'cancel_draft', { draft: 1 });
  release();
  await first;
  assert.equal(f.followUps().length, 1, 'one follow-up, not two');
  assert.match(second.read, /already on its way/);
});

test('h2 a follow-up that does not go releases its claim, so a retry sends it', async () => {
  const f = setup();
  const s = f.open('core');
  await sentLive(f, s);
  f.control.fail = /^FOLLOW-UP/;
  const failed = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(failed.follow_up, 'failed');
  f.control.fail = null;
  const retry = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(retry.follow_up, 'sent');
  assert.equal(f.followUps().length, 2, 'the failed attempt and the retry');
});

test('h3 a follow-up that did not go is not said to have gone: the end tries once more, and if that fails the end message carries the cancellation', async () => {
  const f = setup();
  const s = f.open('core');
  await sentLive(f, s);
  f.control.fail = /^FOLLOW-UP/;
  const cancel = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(cancel.follow_up, 'failed');
  assert.doesNotMatch(cancel.read, /has been sent a follow-up/);
  const end = await f.end(s, [{ who: 'owner', text: 'Done.' }]);
  const head = end.head();
  assert.ok(head.includes('Cancelled by him after it went to you, and no follow-up has reached you yet: do not act on it:'), head);
  assert.ok(head.includes(`1. ${T_NEW}`), head);
  assert.ok(!head.includes('a follow-up said so') && !head.includes('a follow-up told'), head);
  const file = readFileSync(end.file, 'utf8');
  assert.ok(!file.includes('a follow-up said so'), 'the talk file does not say it was told');
  assert.ok(file.includes('no follow-up has reached the agent yet'));
});

test('h3 the end of the talk tries the follow-up once more, and says it went when it does', async () => {
  const f = setup();
  const s = f.open('core');
  await sentLive(f, s);
  f.control.fail = /^FOLLOW-UP/;
  await f.tool(s, 'cancel_draft', { draft: 1 });
  f.control.fail = null;
  const end = await f.end(s, [{ who: 'owner', text: 'Done.' }]);
  assert.ok(end.head().includes(`1. ${T_NEW} (cancelled by him after it went, and a follow-up told you)`), end.head());
  assert.ok(readFileSync(end.file, 'utf8').includes('a follow-up told the agent'));
});

test('h5 in_flight looks up at most 8 PRs at once, and more than one at a time', async () => {
  let inFlight = 0;
  let peak = 0;
  const numbers = Array.from({ length: 12 }, (_, i) => 20 + i);
  const f = setup({
    items: [{ id: 'b2', title: 'Export the list to a file', status: 'built', builder: 'widget-orch', prs: numbers.map((n) => ({ repo: 'widget', number: n })) }],
    prView: async () => {
      inFlight += 1;
      peak = Math.max(peak, inFlight);
      await new Promise((done) => { setTimeout(done, 30); });
      inFlight -= 1;
      return MERGED;
    },
  });
  const flight = await f.tool(f.open('lead'), 'in_flight', {});
  assert.ok(peak > 1 && peak <= 8, `peak ${peak}`);
  for (const n of numbers) assert.ok(flight.read.includes(`widget#${n} is merged on 2026-12-18`), flight.read);
});

test('h5 a PR the forge never answers is unknown at the deadline, and the answer does not wait for it', { timeout: 4000 }, async () => {
  const f = setup({
    items: [{ id: 'b2', title: 'Export the list to a file', status: 'built', builder: 'widget-orch', prs: [{ repo: 'widget', number: 3 }, { repo: 'widget', number: 4 }] }],
    prView: async (_ws, _repo, number) => (number === 4 ? new Promise(() => {}) : MERGED),
    prDeadlineMs: 200,
  });
  const flight = await f.tool(f.open('lead'), 'in_flight', {});
  assert.ok(flight.read.includes('widget#3 is merged on 2026-12-18'), flight.read);
  assert.ok(flight.read.includes('widget#4 is unknown'), flight.read);
});

test('h5 an unknown is kept for about 30 s: a repeat ask does not ask the forge again', async () => {
  const asked = [];
  const f = setup({
    items: [{ id: 'b2', title: 'Export the list to a file', status: 'built', builder: 'widget-orch', prs: [{ repo: 'widget', number: 6 }] }],
    prView: async (_ws, _repo, number) => { asked.push(number); return null; },
  });
  const s = f.open('lead');
  const first = await f.tool(s, 'in_flight', {});
  const second = await f.tool(s, 'in_flight', {});
  assert.ok(first.read.includes('widget#6 is unknown'), first.read);
  assert.ok(second.read.includes('widget#6 is unknown'), second.read);
  assert.equal(asked.length, 1);
});

test('h5 when the open list failed, the answer does not look up every PR', async () => {
  const asked = [];
  const numbers = Array.from({ length: 12 }, (_, i) => 20 + i);
  const f = setup({
    openNull: true,
    items: [{ id: 'b2', title: 'Export the list to a file', status: 'built', builder: 'widget-orch', prs: numbers.map((n) => ({ repo: 'widget', number: n })) }],
    prView: async (_ws, _repo, number) => { asked.push(number); return null; },
  });
  const flight = await f.tool(f.open('lead'), 'in_flight', {});
  assert.ok(asked.length <= 8, `asked ${asked.length}`);
  assert.ok(flight.read.includes('is unknown'));
});

test('a2 in_flight gives each PR its forge state: merged (with when) first, then closed, open and unknown', async () => {
  const f = setup({
    items: [{ id: 'b2', title: 'Export the list to a file', status: 'built', builder: 'widget-orch', prs: [{ repo: 'widget', number: 3 }, { repo: 'widget', number: 4 }, { repo: 'widget', number: 5 }, { repo: 'widget', number: 6 }] }],
    openRows: [{ repo: 'widget', number: 5, title: 'Open one', review: 'APPROVED', statusCheckRollup: [{ conclusion: 'SUCCESS' }], isDraft: false }],
    views: { 3: { state: 'merged', merged_at: '2026-12-18T10:00:00Z', closed_at: '2026-12-18T10:00:00Z' }, 4: { state: 'closed', merged_at: null, closed_at: '2026-12-19T09:00:00Z' }, 6: null },
  });
  const s = f.open('lead');
  const flight = await f.tool(s, 'in_flight', {});
  assert.ok(flight.read.includes('widget#3 is merged on 2026-12-18'), flight.read);
  assert.ok(!/widget#3[^\n;]*(not open|waiting)/i.test(flight.read));
  assert.ok(flight.read.includes('widget#4 was closed without merging on 2026-12-19'), flight.read);
  assert.ok(flight.read.includes('widget#5 is open, review approved, CI green'), flight.read);
  assert.ok(flight.read.includes('widget#6 is unknown: the forge did not answer'), flight.read);
  assert.ok(!flight.read.includes('not open'), 'no PR is called "not open"');
});
