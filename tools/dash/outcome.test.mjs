// The outcome mark a write's failure carries (outcome.mjs, read by app/src/api.ts), and land all's per-PR states (actions.mjs).
// Run directly: node --test tools/dash/outcome.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from './childerr.mjs';
import { callOf, codeOf, kindOf, notRun, outcomeHeaders, outcomeOfCall } from './outcome.mjs';
import { agentMarkOf, createActions, landUnknown } from './actions.mjs';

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

// One Land all on a stand-in cel and a clock that only its pauses move. `answers`: what each land comes to, in order;
// `states`: what each read of a PR says, in order, the last one standing. `log` has both, in the order they ran.
const landing = (answers, states = [null]) => {
  const log = [];
  let clock = 1_000_000;
  const actions = createActions({
    bin: '/x/cel',
    workspaces: () => ['alpha'],
    withheldPr: async () => false,
    runCelFn: async (_bin, args) => { log.push(`land ${args[2]}`); return answers.shift(); },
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
const LANDED = (n) => ({ ok: true, unknown: false, said: `landed widget#${n} on acme/widget` });
const UNSURE = { ok: false, unknown: true, said: 'it is not known whether #7 landed' };
const states = (run) => run.prs.map((p) => [p.ref, p.state]);

test('a land cel refused is refused in its words, and the run goes on', { skip: ownerShell }, async () => {
  const run = await landing([{ ok: false, unknown: false, said: '#7 is not approved' }, LANDED(8)]).start(prs);
  assert.deepEqual(run.prs.map((p) => [p.state, p.said]), [['refused', '#7 is not approved'], ['landed', 'landed widget#8 on acme/widget']]);
});

test('a landing is not known when cel says so with its own exit code, or was stopped; a refusal is an answer', () => {
  assert.equal(landUnknown(Object.assign(new Error('exit 3'), { code: 3 })), true);
  assert.equal(landUnknown(killed), true);
  assert.equal(landUnknown(exited), false);
  assert.equal(landUnknown(null), false);
});

test('no other PR of the repo is landed until the forge says what became of the one not known; then it lands', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, LANDED(8)], [null, null, 'merged']);
  const run = await l.start(prs);
  assert.deepEqual(l.log, ['land widget#7', 'read widget#7', 'read widget#7', 'read widget#7', 'land widget#8']);
  assert.deepEqual(run.prs.map((p) => [p.state, p.said]), [['landed', 'landed widget#7: its answer was lost, and the PR is merged'], ['landed', 'landed widget#8 on acme/widget']]);
});

test('still open is not landed once it reads open twice in a row, and it is never landed again by itself', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, LANDED(8)], ['open', null, 'open', 'open']);
  const run = await l.start(prs);
  assert.deepEqual(l.log, ['land widget#7', ...Array(4).fill('read widget#7'), 'land widget#8']);
  assert.deepEqual([run.prs[0].state, run.prs[0].said], ['refused', 'the merge got no answer, and the PR is still open']);
});

test('another repo does not wait for it', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, { ok: true, unknown: false, said: 'landed gadget#3 on acme/gadget' }, LANDED(8)], [null, 'merged']);
  await l.start({ prs: [...prs.prs, { ws: 'alpha', repo: 'gadget', number: 3 }] });
  assert.deepEqual(l.log, ['land widget#7', 'land gadget#3', 'read widget#7', 'read widget#7', 'land widget#8']);
});

test('never read back: the run ends saying so, the rest of the repo not started; a later read corrects it, and a new Land all waits for it', { skip: ownerShell }, async () => {
  const said = [null];
  const l = landing([UNSURE, LANDED(8)], said);
  const run = await l.start(prs);
  assert.deepEqual(states(run), [['widget#7', 'unknown'], ['widget#8', 'held']]);
  assert.equal(run.prs[1].after, 'widget#7');
  assert.equal(l.log.filter((x) => x.startsWith('land')).length, 1);
  said[0] = 'merged';
  l.later(60000);
  await l.read();
  await new Promise((done) => setTimeout(done, 10));
  assert.deepEqual(states(await l.read()), [['widget#7', 'landed'], ['widget#8', 'held']]);
  assert.deepEqual(states(await l.start({ prs: [prs.prs[1]] })), [['widget#8', 'landed']]);
});

test('a new Land all of a repo with a landing still not known lands nothing there', { skip: ownerShell }, async () => {
  const l = landing([UNSURE, LANDED(8)], [null]);
  await l.start({ prs: [prs.prs[0]] });
  assert.deepEqual(states(await l.start({ prs: [prs.prs[1]] })), [['widget#8', 'held']]);
  assert.deepEqual(l.log.filter((x) => x.startsWith('land')), ['land widget#7']);
});

test('a dashboard an agent started lands nothing: refused with its mark', async () => {
  const actions = createActions({ bin: '/x/cel', workspaces: () => ['alpha'], withheldPr: async () => false, runCelFn: async () => ({ ok: true }), env: { CEL_ROLE: 'lead' } });
  const res = response();
  await actions.handle(request(prs), res, async () => prs);
  assert.equal(res.status, 403);
  assert.deepEqual(res.headers, { 'content-type': 'text/plain', 'x-cel-outcome': 'refused' });
});
