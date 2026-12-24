// The outcome mark a write's failure carries (outcome.mjs, read by app/src/api.ts), and land all's per-PR states (actions.mjs).
// Run directly: node --test tools/dash/outcome.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from './childerr.mjs';
import { callOf, codeOf, kindOf, notRun, outcomeHeaders, outcomeOfCall } from './outcome.mjs';
import { agentMarkOf, createActions, mayHaveMerged, wordsOf } from './actions.mjs';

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

const landed = async (answers) => {
  const seen = [];
  const actions = createActions({
    bin: '/x/cel',
    workspaces: () => ['alpha'],
    withheldPr: async () => false,
    runCelFn: async (_bin, args) => { seen.push(args[2]); return answers.shift(); },
    env: {},
  });
  const res = response();
  await actions.handle(request(prs), res, async () => prs);
  assert.equal(res.status, 202);
  for (let i = 0; i < 50; i++) {
    const r = response();
    await actions.handle({ url: '/api/actions/land-all', method: 'GET' }, r, async () => ({}));
    const run = JSON.parse(r.body).run;
    if (run && run.done) return { run, seen };
    await new Promise((done) => setTimeout(done, 5));
  }
  assert.fail('land all did not finish');
};

test('a land that was stopped is unknown on its PR; a land cel refused is refused in its words; the run goes on', { skip: ownerShell }, async () => {
  const { run } = await landed([{ ok: false, unknown: true, said: '' }, { ok: false, unknown: false, said: '#8 is not approved' }]);
  assert.deepEqual(run.prs.map((p) => [p.state, p.said]), [['unknown', ''], ['refused', '#8 is not approved']]);
});

test('a land whose merge request failed at the forge may have merged; any other refusal did not', () => {
  assert.equal(mayHaveMerged(wordsOf('', '✗ cel pr land: merge of #7 failed (timeout) - check the PR page; nothing here retries a merge\n', false)), true);
  assert.equal(mayHaveMerged(wordsOf('', '✗ cel pr land: #7 is not approved at its head\n', false)), false);
});

test('a dashboard an agent started lands nothing: refused with its mark', async () => {
  const actions = createActions({ bin: '/x/cel', workspaces: () => ['alpha'], withheldPr: async () => false, runCelFn: async () => ({ ok: true }), env: { CEL_ROLE: 'lead' } });
  const res = response();
  await actions.handle(request(prs), res, async () => prs);
  assert.equal(res.status, 403);
  assert.deepEqual(res.headers, { 'content-type': 'text/plain', 'x-cel-outcome': 'refused' });
});
