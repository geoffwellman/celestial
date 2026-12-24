// The outcome mark a write's failure carries (outcome.mjs, read by app/src/api.ts), and land all's per-PR states (actions.mjs).
// Run directly: node --test tools/dash/outcome.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from './childerr.mjs';
import { callOf, codeOf, kindOf, notRun, outcomeHeaders, outcomeOfCall } from './outcome.mjs';
import { agentMarkOf, createActions, headChecked, landState, wordsOf } from './actions.mjs';

// a child process run for real, with the error node gives its callback (null when it ran to the end)
const runChild = (script, opts) => new Promise((done) => {
  execFile('/bin/bash', ['-c', script], opts, (err, out) => done({ err, out: String(out || '') }));
});

test('a command stopped with a number is stopped, not answered: {code:130, killed:true} and {code:143, killed:true} read as no code, unknown', () => {
  for (const code of [130, 143]) {
    const err = Object.assign(new Error('killed'), { code, killed: true, signal: 'SIGTERM' });
    assert.equal(codeOf(err), null);
    assert.deepEqual(callOf(err), { code: null, notRun: false });
    assert.equal(outcomeOfCall(callOf(err)), 'unknown');
  }
  assert.equal(codeOf(Object.assign(new Error('x'), { code: 130, signal: 'SIGKILL' })), null);
});

test('a plain exit 1 is an answer: its code, and refused', () => {
  assert.equal(codeOf(exited), 1);
  assert.equal(outcomeOfCall(callOf(exited)), 'refused');
  assert.equal(codeOf(null), 0);
});

test('a real child that traps TERM and exits 130 on a timeout is stopped: no code, unknown', async () => {
  const { err } = await runChild("trap 'exit 130' TERM; sleep 5 & wait", { timeout: 300 });
  assert.ok(err, 'the child was stopped by the timeout');
  assert.equal(err.killed, true);
  assert.equal(err.code, 130, 'the trap exits with a number, which the stopped child must not read as an answer');
  assert.equal(codeOf(err), null);
  assert.equal(outcomeOfCall(callOf(err)), 'unknown');
});

test('a real child that writes past its maxBuffer is stopped: a string code, no number, unknown', async () => {
  const { err } = await runChild('head -c 100000 /dev/zero', { maxBuffer: 10 });
  assert.ok(err);
  assert.equal(typeof err.code, 'string');
  assert.equal(codeOf(err), null);
  assert.equal(outcomeOfCall(callOf(err)), 'unknown');
});

test('a real child that exits 1 on its own is refused in its own words', async () => {
  const { err } = await runChild('exit 1');
  assert.equal(codeOf(err), 1);
  assert.equal(outcomeOfCall(callOf(err)), 'refused');
});

// land all refuses a dashboard an agent started: a process whose ancestors carry an agent's marks runs its tests skipped
const ownerShell = agentMarkOf({}) === null ? false : 'this process runs under an agent, which land all refuses';

const spawnError = Object.assign(new Error('spawn cel ENOENT'), { code: 'ENOENT', syscall: 'spawn /x/cel', path: '/x/cel' });
const killed = Object.assign(new Error('timed out'), { killed: true, signal: 'SIGTERM' });
const exited = Object.assign(new Error('exit 1'), { code: 1 });

test('a program that never started is not run: refused', () => {
  assert.equal(notRun(spawnError), true);
  assert.equal(outcomeOfCall(callOf(spawnError)), 'refused');
});

test('a stopped call is unknown, never refused', () => {
  assert.equal(notRun(killed), false);
  assert.equal(outcomeOfCall(callOf(killed)), 'unknown');
});

test('a call that exited with its own code answered: refused', () => {
  assert.equal(outcomeOfCall(callOf(exited)), 'refused');
});

test('a call that ended cleanly with no usable answer is unknown', () => {
  assert.equal(outcomeOfCall(callOf(null)), 'unknown');
});

test('no mark on a success; a failure carries its kind, or the status default (5xx unknown, else refused)', () => {
  assert.deepEqual(outcomeHeaders(200), {});
  assert.deepEqual(outcomeHeaders(202), {});
  assert.deepEqual(outcomeHeaders(503, 'refused'), { 'x-cel-outcome': 'refused' });
  assert.deepEqual(outcomeHeaders(409, 'unknown'), { 'x-cel-outcome': 'unknown' });
  assert.deepEqual(outcomeHeaders(502), { 'x-cel-outcome': 'unknown' });
  assert.deepEqual(outcomeHeaders(400), { 'x-cel-outcome': 'refused' });
  assert.equal(kindOf(500), 'unknown');
  assert.equal(kindOf(409), 'refused');
});

const request = (body) => ({ url: '/api/actions/land-all', method: 'POST', body });
const response = () => {
  const res = { status: 0, headers: {}, body: '', writeHead(code, headers = {}) { this.status = code; this.headers = headers; return this; }, end(text = '') { this.body = text; return this; } };
  return res;
};
const prs = { prs: [{ ws: 'alpha', repo: 'widget', number: 7 }, { ws: 'alpha', repo: 'widget', number: 8 }] };

// One Land all on a stand-in cel and a clock that only its pauses move, and a land's `takes`. `answers`: what each land comes
// to, in order; `states`: what each read of a PR says, in order, the last one standing. `log` has both, in the order they ran.
const landing = (answers, states = [null]) => {
  const log = [];
  let clock = 1_000_000;
  const actions = createActions({
    bin: '/x/cel',
    workspaces: () => ['alpha'],
    withheldPr: async () => false,
    runCelFn: async (_bin, args) => { log.push(`land ${args[2]}`); const got = answers.shift(); clock += got.takes ?? 0; return got; },
    readPrFn: async (_bin, pr) => { log.push(`read ${pr.ref}`); return states.length > 1 ? states.shift() : states[0]; },
    pause: async (ms) => { clock += ms; await new Promise((done) => setImmediate(done)); },
    now: () => clock,
    env: {},
  });
  const read = async () => {
    const r = response();
    await actions.handle({ url: '/api/actions/land-all', method: 'GET' }, r, async () => ({}));
    return JSON.parse(r.body).run;
  };
  const start = async (body) => {
    const res = response();
    await actions.handle(request(body), res, async () => body);
    assert.equal(res.status, 202);
    for (let i = 0; i < 400; i++) {
      const run = await read();
      if (run && run.done) return run;
      await new Promise((done) => setTimeout(done, 5));
    }
    return assert.fail('land all did not finish');
  };
  return { log, start, read, later: (ms) => { clock += ms; } };
};
const HEAD = 'a'.repeat(40), OTHER = 'b'.repeat(40);
const LANDED = (n) => ({ state: 'landed', said: `landed widget#${n} on acme/widget` });
const UNSURE = { state: 'unknown', said: `it is not known whether #7 landed at ${HEAD}: the merge gave no clear answer` };
const MERGED = { state: 'merged', head: HEAD }, OPEN = { state: 'open', head: HEAD };
const states = (run) => run.prs.map((p) => [p.ref, p.state]);
const lands = (l) => l.log.filter((x) => x.startsWith('land'));

test('a land cel refused is refused in its words, and the run goes on', { skip: ownerShell }, async () => {
  const run = await landing([{ state: 'refused', said: '#7 is not approved' }, LANDED(8)]).start(prs);
  assert.deepEqual(run.prs.map((p) => [p.state, p.said]), [['refused', '#7 is not approved'], ['landed', 'landed widget#8 on acme/widget']]);
});

test('a landing goes by cel\'s exit code: 3 not known, 4 merged at another head, any other an answer; a stopped one is not known', () => {
  const exit = (code) => Object.assign(new Error(`exit ${code}`), { code });
  assert.deepEqual([null, exited, exit(3), exit(4), killed].map(landState), ['landed', 'refused', 'unknown', 'merged', 'unknown']);
});

test('the head cel had checked is read from its own line; a line without one names none', () => {
  const line = `✗ cel pr land: it is not known whether #7 landed at ${HEAD}: the merge gave no clear answer (timeout) and the PR could not be read back.\n`;
  assert.equal(headChecked(wordsOf(line, '', false)), HEAD);
  assert.equal(headChecked(''), null);
});

test('no other PR of the repo is landed until the forge says what became of the one not known; then it lands', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, LANDED(8)], [null, null, MERGED]);
  const run = await l.start(prs);
  assert.deepEqual(l.log, ['land widget#7', 'read widget#7', 'read widget#7', 'read widget#7', 'land widget#8']);
  assert.deepEqual(run.prs.map((p) => [p.state, p.said]), [['landed', 'landed widget#7: its answer was lost, and the PR is merged at the head that was checked'], ['landed', 'landed widget#8 on acme/widget']]);
});

test('merged at another head, or with no known head to compare, is never landed, and the rest of the repo is not started', { skip: ownerShell }, async () => {
  const cases = [
    [UNSURE, { state: 'merged', head: OTHER }, `it is merged at ${OTHER}, not at the head that was checked (${HEAD})`],
    [{ state: 'unknown', said: '' }, MERGED, `it is merged at ${HEAD}, and cel was stopped before it said which head it had checked`],
  ];
  for (const [answer, read, said] of cases) {
    const l = landing([answer, LANDED(8)], [read]);
    const run = await l.start(prs);
    assert.deepEqual(run.prs.map((p) => [p.state, p.said]), [['merged', said], ['held', 'widget#7 is merged, but not shown to be what was checked']]);
    assert.deepEqual(lands(l), ['land widget#7']);
    // the owner has seen it: his next Land all goes on
    assert.deepEqual(states(await l.start({ prs: [prs.prs[1]] })), [['widget#8', 'landed']]);
  }
});

test('merged with no head named says nothing about the landing: it stays not known', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, LANDED(8)], [{ state: 'merged', head: null }]);
  assert.deepEqual(states(await l.start(prs)), [['widget#7', 'unknown'], ['widget#8', 'held']]);
});

test('cel itself found it merged at another head: said so, and the rest of the repo is not started; another repo goes on', { skip: ownerShell }, async () => {
  const l = landing([{ state: 'merged', said: `#7 is merged, but at ${OTHER}` }, { state: 'landed', said: 'landed gadget#3 on acme/gadget' }]);
  const run = await l.start({ prs: [...prs.prs, { ws: 'alpha', repo: 'gadget', number: 3 }] });
  assert.deepEqual(states(run), [['widget#7', 'merged'], ['widget#8', 'held'], ['gadget#3', 'landed']]);
  assert.deepEqual(l.log, ['land widget#7', 'land gadget#3']);
});

test('lands that take an hour, before or after the doubt, leave it its whole wait: it is read, and the held PR lands', { skip: ownerShell }, async () => {
  const HOUR = 60 * 60 * 1000;
  const gadget = { ws: 'alpha', repo: 'gadget', number: 3 };
  const slow = { state: 'landed', said: 'landed gadget#3 on acme/gadget', takes: HOUR };
  const before = landing([slow, UNSURE, LANDED(8)], [null, MERGED]);
  assert.deepEqual(states(await before.start({ prs: [gadget, ...prs.prs] })), [['gadget#3', 'landed'], ['widget#7', 'landed'], ['widget#8', 'landed']]);
  const after = landing([UNSURE, slow, LANDED(8)], [null, MERGED]);
  assert.deepEqual(states(await after.start({ prs: [prs.prs[0], gadget, prs.prs[1]] })), [['widget#7', 'landed'], ['gadget#3', 'landed'], ['widget#8', 'landed']]);
});

test('the PR that is not known, sent again in a new Land all, shares the answer and is not landed a second time', { skip: ownerShell }, async () => {
  const said = [null];
  const l = landing([UNSURE, LANDED(8)], said);
  await l.start({ prs: [prs.prs[0]] });
  said[0] = MERGED;
  const run = await l.start(prs);
  assert.deepEqual(states(run), [['widget#7', 'landed'], ['widget#8', 'landed']]);
  assert.deepEqual(lands(l), ['land widget#7', 'land widget#8']);
});

test('still open is not landed once it reads open twice in a row, and it is never landed again by itself', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, LANDED(8)], [OPEN, null, OPEN, OPEN]);
  const run = await l.start(prs);
  assert.deepEqual(l.log, ['land widget#7', ...Array(4).fill('read widget#7'), 'land widget#8']);
  assert.deepEqual([run.prs[0].state, run.prs[0].said], ['refused', 'the merge got no answer, and the PR is still open']);
});

test('another repo does not wait for it', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, { state: 'landed', said: 'landed gadget#3 on acme/gadget' }, LANDED(8)], [null, MERGED]);
  await l.start({ prs: [...prs.prs, { ws: 'alpha', repo: 'gadget', number: 3 }] });
  assert.deepEqual(l.log, ['land widget#7', 'land gadget#3', 'read widget#7', 'read widget#7', 'land widget#8']);
});

test('never read back: the run ends saying so, the rest of the repo not started; a later read corrects it, and a new Land all waits for it', { skip: ownerShell }, async () => {
  const said = [null];
  const l = landing([UNSURE, LANDED(8)], said);
  const run = await l.start(prs);
  assert.deepEqual(states(run), [['widget#7', 'unknown'], ['widget#8', 'held']]);
  assert.equal(run.prs[1].said, 'not sure widget#7 landed');
  assert.equal(lands(l).length, 1);
  said[0] = MERGED;
  l.later(60000);
  await l.read();
  await new Promise((done) => setTimeout(done, 10));
  assert.deepEqual(states(await l.read()), [['widget#7', 'landed'], ['widget#8', 'held']]);
  assert.equal((await l.read()).prs[1].said, 'it waited for widget#7, which is known now');
  assert.deepEqual(states(await l.start({ prs: [prs.prs[1]] })), [['widget#8', 'landed']]);
});

test('a new Land all of a repo with a landing still not known lands nothing there', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, LANDED(8)], [null]);
  await l.start({ prs: [prs.prs[0]] });
  assert.deepEqual(states(await l.start({ prs: [prs.prs[1]] })), [['widget#8', 'held']]);
  assert.deepEqual(lands(l), ['land widget#7']);
});

test('a dashboard an agent started lands nothing: refused with its mark', async () => {
  const actions = createActions({ bin: '/x/cel', workspaces: () => ['alpha'], withheldPr: async () => false, runCelFn: async () => ({ ok: true }), env: { CEL_ROLE: 'lead' } });
  const res = response();
  await actions.handle(request(prs), res, async () => prs);
  assert.equal(res.status, 403);
  assert.deepEqual(res.headers, { 'content-type': 'text/plain', 'x-cel-outcome': 'refused' });
});
