// The outcome mark a write's failure carries (outcome.mjs, read by app/src/api.ts), and land all's per-PR states (actions.mjs).
// Run directly: node --test tools/dash/outcome.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { callOf, kindOf, notRun, outcomeHeaders, outcomeOfCall } from './outcome.mjs';
import { agentMarkOf, createActions } from './actions.mjs';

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

test('a dashboard an agent started lands nothing: refused with its mark', async () => {
  const actions = createActions({ bin: '/x/cel', workspaces: () => ['alpha'], withheldPr: async () => false, runCelFn: async () => ({ ok: true }), env: { CEL_ROLE: 'lead' } });
  const res = response();
  await actions.handle(request(prs), res, async () => prs);
  assert.equal(res.status, 403);
  assert.deepEqual(res.headers, { 'content-type': 'text/plain', 'x-cel-outcome': 'refused' });
});
