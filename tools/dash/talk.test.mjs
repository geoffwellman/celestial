// The talk's server half (talk.mjs), driven through its own tools and end route with a stand-in `cel`: nothing is
// sent to a real agent, and no voice session is opened. b242: a cancelled request is never sent; a PR's state is
// what the forge says (merged, closed, open or unknown); the answer of a tool says what became of a request.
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
const LINES_HEARD = [
  { who: 'model', text: 'Here is what I will send core: ' },
  { who: 'owner', text: 'Sure.' },
];

// one workspace of one product, a talk held in it, and the stand-in cel: every mail it is given is kept
const setup = ({ openRows = [], views = {}, items = [] } = {}) => {
  const root = mkdtempSync(join(tmpdir(), 'talk-test-'));
  const wsdir = join(root, 'alpha');
  mkdirSync(join(wsdir, '.cel', 'products', 'widget', 'core', 'talks'), { recursive: true });
  mkdirSync(join(wsdir, '.cel', 'products', 'widget', 'lead', 'talks'), { recursive: true });
  writeFileSync(join(wsdir, 'workspace.yaml'), 'products: []\n');
  const mail = [];
  const run = async (cmd, args) => {
    if (cmd === 'yq') return JSON.stringify([{ name: 'widget', repos: ['widget'], lead: true }]);
    if (cmd === 'bash') return args[args.length - 1];
    if (args[0] === 'inbox' && args[1] === 'send') {
      mail.push({ to: args[2], text: args[3], from: args[args.indexOf('--from') + 1] });
      return 'sent';
    }
    if (args[0] === 'backlog' && args[1] === 'list') return JSON.stringify(items);
    if (args[0] === 'decide') return '';
    return null;
  };
  const talk = createTalk({
    run, CEL: () => 'cel', CEL_ROOT: root, STATE_DIR: join(root, 'state'),
    workspaces: () => [{ name: 'alpha', wsdir, path: wsdir }],
    openPrs: async () => openRows,
    prView: async (_ws, _repo, number) => views[number] ?? null,
    visibleCards: async (list) => list,
    withheldPr: async () => false,
    pipelines: { owners: async () => false, start: async () => [500, ''] },
    providers: { gemini: { name: 'gemini', label: 'Gemini', defaultModel: 'm', defaultVoice: 'v', usdPerMinute: 0.02, rateSource: 'test', configured: () => true, missingLine: '', startMs: 60000, explainClose: () => null } },
    configFile: () => join(root, 'missing.yaml'),
    now: () => T0,
  });
  // a talk this server granted: its record on disk, as the grant leaves it
  const open = (to) => {
    const id = 'a1b2c3d4';
    const dir = join(root, 'state', 'talk', 'sessions');
    mkdirSync(dir, { recursive: true });
    const s = {
      id, ws: 'alpha', product: 'widget', repos: ['widget'], to, provider: 'gemini', model: 'm', voice: 'v', who: 'owner',
      at: iso(T0), minutes: 10, usd: 0.2, expires: iso(T0 + 600000), startBy: iso(T0 + 60000), drafts: [],
    };
    writeFileSync(join(dir, `${id}.json`), JSON.stringify(s));
    return s;
  };
  const current = (s) => JSON.parse(readFileSync(join(root, 'state', 'talk', 'sessions', `${s.id}.json`), 'utf8'));
  // the page ends the talk with what it heard; the end hand-off is the one message to the agent's mailbox
  const end = async (s, lines) => {
    let body = '';
    const res = { writeHead() { return this; }, end(t) { body = t; } };
    const req = { method: 'POST', url: '/api/talk/end', headers: {} };
    await talk.handle(req, res, async () => ({ session: s.id, ws: 'alpha', transcript: lines }));
    const dir = join(wsdir, '.cel', 'products', 'widget', s.to === 'core' ? 'core' : 'lead', 'talks');
    const file = join(dir, readdirSync(dir).find((f) => f.endsWith(`${s.id}.md`)));
    return { reply: JSON.parse(body), file, head: () => mail.filter((m) => m.from === 'talk').map((m) => m.text)[0].split('\nTranscript (kept at')[0] };
  };
  return { talk, mail, open, current, end, tool: (s, name, args, heard) => talk.tool(current(s), name, args, heard) };
};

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
  const sentDuring = await f.tool(s, 'hand_off', { draft: 2 }, { lines: [{ who: 'model', text: `${LINES_HEARD[0].text}${T_NEW}. Shall I send it now?` }, LINES_HEARD[1]], count: 2 });
  assert.equal(sentDuring.sent, 'core');
  // the talk ends: the end hand-off carries what is not sent, and not the cancelled request
  const end = await f.end(s, [{ who: 'owner', text: 'Hand it over.' }, { who: 'model', text: 'Sent.' }]);
  const head = end.head();
  assert.ok(!head.includes(`1. ${T_CANCEL}`), 'the cancelled request is not in the end-of-talk message');
  assert.ok(head.includes(`2. ${T_NEW}`), 'the request that was sent during the talk is still listed as sent');
  assert.equal(f.mail.filter((m) => m.from === 'owner').length, 1, 'only the yes to the second request went during the talk, and no follow-up is due for a request never sent');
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
  await f.tool(s, 'draft_request', { title: T_NEW, why: 'Sent live.' });
  assert.equal((await f.tool(s, 'hand_off', { draft: 1 }, { lines: [{ who: 'model', text: `Here is what I will send core: ${T_NEW}. Shall I send it now?` }, LINES_HEARD[1]], count: 2 })).sent, 'core');
  const cancel = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(cancel.cancelled, 1);
  assert.equal(cancel.sent, true);
  assert.equal(cancel.follow_up, 'sent');
  assert.match(cancel.read, /cannot be unsent/);
  const followUps = f.mail.filter((m) => m.from === 'owner' && m.text.startsWith('FOLLOW-UP'));
  assert.equal(followUps.length, 1, 'one follow-up to core');
  assert.equal(followUps[0].to, 'root');
  assert.match(followUps[0].text, /cancelled/);
  // asked again, it is not told twice
  const again = await f.tool(s, 'cancel_draft', { draft: 1 });
  assert.equal(again.follow_up, 'already sent');
  assert.equal(f.mail.filter((m) => m.text.startsWith('FOLLOW-UP')).length, 1);
  const end = await f.end(s, [{ who: 'owner', text: 'Cancel it.' }]);
  assert.ok(end.head().includes(`1. ${T_NEW} (cancelled by him after it went, and a follow-up said so)`), end.head());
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
  const late = await f.tool(s, 'hand_off', { draft: 1 }, { lines: [{ who: 'model', text: `Here is what I will send core: ${T_CANCEL}. Shall I send it now?` }, LINES_HEARD[1]], count: 2 });
  assert.match(late.error, /was cancelled, so it is not sent/);
  assert.equal(f.mail.filter((m) => m.from === 'owner').length, 0);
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
