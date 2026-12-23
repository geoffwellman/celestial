// A bot's session on the box (b163, host slice 1): the pool and model it bills, its spend and cap, stop(), and the
// broker every request goes through - over real git (a bare "origin" and a workspace checkout), a fake gateway door
// and a fake forge. Nothing reaches a model, a forge or the box's gateway. Stand-in names throughout.
import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, mkdirSync, chmodSync, rmSync, symlinkSync, cpSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync, spawnSync } from 'node:child_process';
import { validateBot } from '../tools/bots/config.mjs';
import { authorize, grantsOf } from '../tools/bots/guard.mjs';
import { openStore } from '../tools/bots/store.mjs';
import { runBot } from '../tools/bots/run.mjs';
import { liveRuntime, liveGateway, liveHost, routeOf, readToken, priceOf, SESSION_LIMITS } from '../tools/bots/session.mjs';
import { makeBroker, LIMITS } from '../tools/bots/broker.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
// THE SCRATCH FOLDERS THIS FILE MAKES ARE REMOVED WHEN IT ENDS (see tests/bots.test.mjs).
const made = [];
after(() => { for (const d of made) rmSync(d, { recursive: true, force: true }); });
const tmp = () => { const d = mkdtempSync(join(tmpdir(), 'cel-test-botsession-')); made.push(d); return d; };
const cleanEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('GIT_')));
const git = (cwd, ...args) => execFileSync('git', args, { cwd, encoding: 'utf8', env: { ...cleanEnv, GIT_CONFIG_GLOBAL: '/dev/null', GIT_AUTHOR_NAME: 'a', GIT_AUTHOR_EMAIL: 'a@example.invalid', GIT_COMMITTER_NAME: 'a', GIT_COMMITTER_EMAIL: 'a@example.invalid' } }).trim();
const DOOR_TOKEN = 'door-token-for-alpha-0001';
const BOX_LOGIN = 'box-own-login-never-sent';
const fast = { ...SESSION_LIMITS, capGraceMs: 20 };

// ---- fixtures: a workspace with four repos, each a checkout of its own bare origin, built once and copied per use ----
const repoFixture = (dir, name) => {
  const origin = join(dir, 'origins', `${name}.git`);
  const seed = join(dir, 'seed', name);
  mkdirSync(seed, { recursive: true });
  git(seed, 'init', '-q', '-b', 'main');
  writeFileSync(join(seed, 'README.md'), `# ${name}\n`);
  mkdirSync(join(seed, 'src')); writeFileSync(join(seed, 'src', 'a.txt'), 'alpha\n');
  mkdirSync(join(seed, '.github', 'workflows'), { recursive: true }); writeFileSync(join(seed, '.github', 'workflows', 'ci.yml'), 'on: push\n');
  symlinkSync('README.md', join(seed, 'link'));
  git(seed, 'add', '-A'); git(seed, 'commit', '-q', '-m', 'seed');
  git(dir, 'clone', '-q', '--bare', seed, origin);
  const checkout = join(dir, 'ws', 'repos', name);
  git(dir, 'clone', '-q', origin, checkout);
  return { name, dir: checkout, read_only: false, pr: 'required', default_branch: 'main', origin };
};
const SPECS = [['widget', {}], ['gadget', {}], ['vendor', { read_only: true }], ['scratch', { pr: 'none' }]];
let template = null;
const workspace = () => {
  if (!template) { template = tmp(); for (const [name] of SPECS) repoFixture(template, name); }
  const dir = tmp();
  cpSync(template, dir, { recursive: true, verbatimSymlinks: true });
  const repos = SPECS.map(([name, over]) => ({ name, dir: join(dir, 'ws', 'repos', name), read_only: false, pr: 'required', default_branch: 'main', origin: join(dir, 'origins', `${name}.git`), ...over }));
  return { dir, ws: { name: 'alpha', dir: join(dir, 'ws'), repos, product_repos: ['widget', 'vendor', 'scratch'] } };
};
const refsOf = (repo) => git(repo.origin, 'for-each-ref', '--format=%(refname) %(objectname)');

const facts = (over = {}) => ({
  set: true, ok: true, applied: true, faults: [],
  workspace: { name: 'alpha', pool: 'work', from: 'map' }, pool: { name: 'work', usable: 1, size: 2 },
  door_url: 'http://door.invalid', token_file: '/nonexistent/door/tokens/alpha', models: { scout: 'claude-haiku-5-5', plan: 'claude-opus-5-5:auto' },
  ...over,
});

const prBot = { id: 'tidy', about: 'tidies', enabled: true, scope: { kind: 'product', workspace: 'alpha', product: 'widget' }, watches: { repos: ['widget'] }, run: { mode: 'heartbeat', every_minutes: 60 }, may: 'pr', cap: { per_run_usd: 0.05, per_day_usd: 0.5 }, results: { to: 'backlog' }, instructions: 'tidy the widget' };
const readBot = { id: 'look', enabled: true, scope: { kind: 'box', workspace: 'alpha' }, watches: { repos: ['widget'] }, run: { mode: 'heartbeat', every_minutes: 60 }, may: 'read', cap: { per_run_usd: 0.05, per_day_usd: 0.5 }, results: { to: 'report' }, instructions: 'look' };
// the guard as the round will hand it: the host's product repos come in as the second argument
const guardOf = (bot) => (action, repos) => authorize({ ...bot, product_repos: repos }, action);
const specOf = (bot, store, over = {}) => ({
  bot: bot.id, scope: bot.scope, fresh: true, instructions: bot.instructions, memoryPath: store.memoryPath, memory: store.memory(),
  pool: bot.scope.workspace, model: bot.model || 'cheapest', maxUsd: bot.cap.per_run_usd, watches: bot.watches, grants: grantsOf(bot),
  facts: null, events: [], guard: guardOf(bot), ...over,
});

// a gateway door that answers from a script: each /v1/messages takes the next reply (a function of the request body,
// or 'hang' - an answer that never comes until the request is aborted)
const door = (replies, { served = ['work/claude-haiku-5-5', 'work/claude-sonnet-5-5'] } = {}) => {
  const seen = []; const aborted = [];
  const fetch = async (url, init = {}) => {
    seen.push({ url, headers: init.headers || {}, body: init.body ? JSON.parse(init.body) : null });
    if (url.endsWith('/v1/models')) return new Response(JSON.stringify({ data: served.map((id) => ({ id })) }), { status: 200 });
    const next = replies.shift();
    if (next === 'hang' || next === undefined) {
      return new Promise((_, rej) => init.signal.addEventListener('abort', () => { aborted.push(url); rej(new Error('aborted')); }, { once: true }));
    }
    const r = typeof next === 'function' ? next(seen[seen.length - 1].body) : next;
    return new Response(JSON.stringify(r.body || r), { status: r.status || 200 });
  };
  return { fetch, seen, aborted, messages: () => seen.filter((s) => s.url.endsWith('/v1/messages')) };
};
const say = (content, usage = { input_tokens: 1000, output_tokens: 200 }) => ({ content, stop_reason: content.some((c) => c.type === 'tool_use') ? 'tool_use' : 'end_turn', usage });
const use = (name, input, id = `u-${name}-${Math.random().toString(36).slice(2, 8)}`) => ({ type: 'tool_use', id, name, input });
const finish = (findings, report) => say([use('finish', { findings, ...(report ? { report } : {}) })]);

// a fake forge: what was asked, and the PRs it holds
const forge = () => {
  const calls = []; const open = [];
  return {
    calls, open,
    prList: async (a) => { calls.push(['list', a]); return open.filter((p) => p.repo === a.repo && p.head === a.head); },
    prOpen: async (a) => { calls.push(['open', { ...a, body: readFileSync(a.bodyFile, 'utf8') }]); const pr = { repo: a.repo, head: a.head, number: 41 + open.length, url: `https://forge.invalid/pr/${41 + open.length}`, draft: false }; open.push(pr); return pr; },
  };
};
const hostOf = ({ ws, gw, fg = forge(), pool = facts() }) => ({
  pool: async () => pool, workspace: async () => ws, readToken: () => DOOR_TOKEN, fetch: gw.fetch,
  git: liveHost().git, prList: fg.prList, prOpen: fg.prOpen, fg,
});

// ---- the pool and the model --------------------------------------------------------------------------------------
test('b1 the workspace name is looked up: its pool, and "cheapest" is its scout class model, in that pool', () => {
  const r = routeOf(facts(), { workspace: 'alpha', model: 'cheapest' });
  assert.equal(r.model, 'work/claude-haiku-5-5');
  assert.equal(r.pool, 'work');
  assert.deepEqual(r.price, priceOf('claude-haiku-5-5'));
  for (const m of ['claude-sonnet-5-5', 'work/claude-sonnet-5-5', 'celgw/work/claude-sonnet-5-5', 'claude-sonnet-5-5:auto']) {
    assert.equal(routeOf(facts(), { workspace: 'alpha', model: m }).model, 'work/claude-sonnet-5-5', m);
  }
  // a box default pool bills as surely: the model names it, and the gateway serves it only from that pool's accounts
  assert.equal(routeOf(facts({ workspace: { name: 'alpha', pool: 'work', from: 'box default' } }), { workspace: 'alpha', model: 'cheapest' }).pool, 'work');
});

test('b1 no enforced pool, no run: each refusal says why', () => {
  const cases = [
    [facts({ set: false }), 'cheapest', /not set on this box/],
    [facts({ ok: false, faults: ['gateway.pools.work: something'] }), 'cheapest', /has a fault \(gateway\.pools\.work/],
    [facts({ applied: false }), 'cheapest', /not applied/],
    [facts({ workspace: null }), 'cheapest', /no workspace named alpha/],
    [facts({ workspace: { name: 'alpha', pool: null, from: 'none' } }), 'cheapest', /has no pool/],
    [facts({ pool: { name: 'work', usable: 0, size: 2 } }), 'cheapest', /no usable account/],
    [facts({ models: {} }), 'cheapest', /no scout-class model/],
    [facts(), 'personal/claude-haiku-5-5', /bill pool work; the model personal\/claude-haiku-5-5 names personal/],
    [facts(), 'omp/claude-haiku-5-5', /names omp/],
    [facts(), 'gpt-5', /not a Claude model id/],
    [facts(), 'claude-fable-5', /no price is known/],
  ];
  for (const [f, model, why] of cases) {
    const r = routeOf(f, { workspace: 'alpha', model });
    assert.ok(r instanceof Error, `${model}: ${JSON.stringify(r)}`);
    assert.match(r.message, why);
  }
});

test('b1 start refuses before any request: a model the pool does not serve, an unsafe token, a spec not the bot\'s own', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), prBot.id);
  const gw = door([], { served: ['work/claude-sonnet-5-5'] });
  await assert.rejects(liveRuntime({ store, bot: prBot, host: hostOf({ ws, gw }) }).start(specOf(prBot, store)), /does not serve claude-haiku-5-5 in pool work/);
  const gw2 = door([]);
  const host = hostOf({ ws, gw: gw2 });
  const rt = liveRuntime({ store, bot: prBot, host });
  await assert.rejects(rt.start(specOf(prBot, store, { pool: 'beta' })), /bills beta, but tidy is alpha's/);
  await assert.rejects(rt.start(specOf(prBot, store, { memoryPath: join(tmp(), 'MEMORY.md') })), /another memory/);
  await assert.rejects(rt.start(specOf(prBot, store, { scope: { kind: 'box', workspace: 'alpha' } })), /scope is not tidy's own/);
  await assert.rejects(rt.start(specOf(prBot, store, { guard: undefined })), /no guard/);
  await assert.rejects(rt.start(specOf(prBot, store, { fresh: false })), /fresh each round/);
  await assert.rejects(liveRuntime({ store, bot: prBot, host: { ...host, pool: async () => facts({ applied: false }) } }).start(specOf(prBot, store)), /not applied/);
  await assert.rejects(liveRuntime({ store, bot: prBot, host: { ...host, readToken } }).start(specOf(prBot, store)), /no door token yet/);
  assert.equal(gw.messages().length + gw2.messages().length, 0);
});

test('b1 the door token is read only from a private file of this user', () => {
  const d = tmp();
  const f = join(d, 'alpha'); writeFileSync(f, `${DOOR_TOKEN}\n`, { mode: 0o600 });
  assert.equal(readToken(f), DOOR_TOKEN);
  chmodSync(f, 0o640); assert.throws(() => readToken(f), /not private/);
  chmodSync(f, 0o600); symlinkSync(f, join(d, 'link')); assert.throws(() => readToken(join(d, 'link')), /no door token/);
  writeFileSync(join(d, 'short'), 'x', { mode: 0o600 }); assert.throws(() => readToken(join(d, 'short')), /does not hold a token/);
});

test('b1 a round bills the pool through the door only: the door token, the pooled model, its own session id - never the box login', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), prBot.id);
  const keep = process.env.ANTHROPIC_API_KEY; process.env.ANTHROPIC_API_KEY = BOX_LOGIN;
  try {
    const gw = door([finish([{ id: 'x', text: 'one thing' }], 'all said')]);
    const rt = liveRuntime({ store, bot: prBot, host: hostOf({ ws, gw }), limits: fast });
    const a = await rt.start(specOf(prBot, store));
    assert.deepEqual(await a.done, { report: 'all said', findings: [{ id: 'x', text: 'one thing' }] });
    const b = await rt.start(specOf(prBot, store));
    await b.stop('owner');
    assert.notEqual(a.id, b.id);
    for (const s of gw.seen) {
      assert.equal(s.headers.authorization, `Bearer ${DOOR_TOKEN}`);
      assert.ok(!JSON.stringify(s).includes(BOX_LOGIN));
      assert.ok(s.url.startsWith('http://door.invalid/'));
    }
    const [m] = gw.messages();
    assert.equal(m.body.model, 'work/claude-haiku-5-5');
    assert.equal(m.headers['x-session-id'], a.id);
    assert.match(m.body.system, /tidy the widget/);
    assert.match(m.body.system, /# tidy - memory/);
    assert.deepEqual(m.body.tools.map((t) => t.name), ['repo_read', 'repo_write', 'pr_open', 'memory_write', 'finish']);
    // what the gateway's usage says it cost, never what the model says
    assert.equal(await liveGateway().spent(a.id), (1000 * 1 + 200 * 5) / 1e6);
  } finally { if (keep === undefined) delete process.env.ANTHROPIC_API_KEY; else process.env.ANTHROPIC_API_KEY = keep; }
});

test('b1 a read-only bot is handed reading, its memory and finish - no write or PR tool', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), readBot.id);
  const gw = door([finish([])]);
  const s = await liveRuntime({ store, bot: readBot, host: hostOf({ ws, gw }), limits: fast }).start(specOf(readBot, store));
  await s.done;
  assert.deepEqual(gw.messages()[0].body.tools.map((t) => t.name), ['repo_read', 'memory_write', 'finish']);
});

// ---- spend and the cap ---------------------------------------------------------------------------------------------
test('b2 a request that cannot fit in what is left is never sent: the session ends at its cap', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), prBot.id);
  const gw = door([finish([])]);
  const s = await liveRuntime({ store, bot: prBot, host: hostOf({ ws, gw }), limits: fast }).start(specOf(prBot, store, { maxUsd: 0.001 }));
  await assert.rejects(s.done, (e) => e.code === 'cap' && /stopped at its cap/.test(e.message));
  assert.equal(gw.messages().length, 0);
  assert.equal(await liveGateway().spent(s.id), 0);
});

test('b2 each request is reserved within the cap; once spend leaves no room the next is not sent', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), prBot.id);
  const gw = door([say([use('memory_write', { text: 'noted' })], { input_tokens: 48000, output_tokens: 200 }), finish([])]);
  const s = await liveRuntime({ store, bot: prBot, host: hostOf({ ws, gw }), limits: fast }).start(specOf(prBot, store, { maxUsd: 0.05 }));
  await assert.rejects(s.done, (e) => e.code === 'cap');
  const [m] = gw.messages();
  assert.equal(gw.messages().length, 1);
  assert.ok(m.body.max_tokens <= SESSION_LIMITS.maxTokens && m.body.max_tokens >= SESSION_LIMITS.minTokens);
  assert.equal(await liveGateway().spent(s.id), (48000 + 200 * 5) / 1e6);
});

test('b2 the round stops a session past its cap and says capped; what it spent is billed', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), readBot.id);
  const gw = door([say([use('memory_write', { text: 'a' })], { input_tokens: 100000, output_tokens: 10 }), finish([])]);
  const runtime = liveRuntime({ store, bot: readBot, host: hostOf({ ws, gw }), limits: { ...SESSION_LIMITS, capGraceMs: 2000 } });
  const row = await runBot({ bot: readBot, store, runtime, gateway: liveGateway(), trigger: 'manual', pollMs: 10 });
  assert.equal(row.outcome, 'capped');
  assert.equal(row.spent, (100000 + 10 * 5) / 1e6);
  assert.equal(store.state().runs.at(-1).outcome, 'capped');
});

test('b2 a round with the session: reports what finish returned and records what the gateway billed', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), readBot.id);
  const gw = door([say([use('repo_read', { repo: 'widget', path: 'README.md' })]), finish([{ id: 'r', text: 'readme is short' }])]);
  const runtime = liveRuntime({ store, bot: readBot, host: hostOf({ ws, gw }), limits: fast });
  const reports = [];
  const row = await runBot({ bot: readBot, store, runtime, gateway: liveGateway(), sinks: { report: async (b, t) => { reports.push(t); return 'page'; } }, pollMs: 10 });
  assert.equal(row.outcome, 'reported');
  assert.equal(row.spent, 2 * (1000 + 200 * 5) / 1e6);
  assert.deepEqual(reports, ['- readme is short']);
  const result = JSON.parse(gw.messages()[1].body.messages.at(-1).content[0].content);
  assert.equal(result.ok, true);
  assert.equal(result.result.text, '# widget\n');
});

// ---- stop() -----------------------------------------------------------------------------------------------------
test('b3 stop ends the request in flight and settles done at once; again is harmless; what was reserved stays billed', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), prBot.id);
  const gw = door(['hang']);
  const s = await liveRuntime({ store, bot: prBot, host: hostOf({ ws, gw }), limits: fast }).start(specOf(prBot, store));
  while (!gw.messages().length) await new Promise((r) => setTimeout(r, 2));
  const t0 = Date.now();
  await s.stop('owner');
  assert.ok(Date.now() - t0 < 1000);
  assert.deepEqual(await s.done, {});
  assert.equal(gw.aborted.length, 1);
  const spent = await liveGateway().spent(s.id);
  assert.ok(spent > 0, 'a request cut off is billed its reservation');
  await s.stop('owner'); await s.stop('cap');
  assert.equal(await liveGateway().spent(s.id), spent);
  assert.equal(gw.messages().length, 1);
});

test('b3 stop for an error rejects done; the owner stop mid-round says stopped', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), readBot.id);
  const gw = door(['hang']);
  const s = await liveRuntime({ store, bot: readBot, host: hostOf({ ws, gw }), limits: fast }).start(specOf(readBot, store));
  await s.stop('error');
  await assert.rejects(s.done, /the session was stopped/);

  const gw2 = door(['hang']);
  const runtime = liveRuntime({ store, bot: readBot, host: hostOf({ ws, gw: gw2 }), limits: fast });
  const round = runBot({ bot: readBot, store, runtime, gateway: liveGateway(), pollMs: 10 });
  while (!gw2.messages().length) await new Promise((r) => setTimeout(r, 2));
  store.stop(true);
  const row = await round;
  assert.equal(row.outcome, 'stopped');
  assert.ok(row.spent > 0);
});

test('b3 a stop during a write leaves no half-made branch', async () => {
  const { ws } = workspace();
  const widget = ws.repos[0];
  const before = refsOf(widget);
  const ac = new AbortController();
  const host = { ...hostOf({ ws, gw: door([]) }), git: (args, o) => { if (args.includes('push')) ac.abort(); return liveHost().git(args, o); } };
  const store = openStore(tmp(), prBot.id);
  const b = makeBroker({ bot: prBot, ws, guard: guardOf(prBot), store, host, signal: ac.signal, sessionId: 's' });
  const r = await b.submit({ kind: 'repo.write', repo: 'widget', branch: 'bot/tidy/x', files: [{ path: 'src/b.txt', content: 'b\n' }], message: 'add b' });
  assert.equal(r.ok, false);
  assert.equal(refsOf(widget), before);
});

// ---- the broker: the guard, ownership, forgery, limits ---------------------------------------------------------
const brokerOf = (bot, { guard = guardOf(bot), ws: w } = {}) => {
  const { ws } = w ? { ws: w } : workspace();
  const fg = forge();
  const store = openStore(tmp(), bot.id);
  const host = hostOf({ ws, gw: door([]), fg });
  const calls = [];
  const g = (a, repos) => { calls.push([a, repos]); return guard(a, repos); };
  return { ws, fg, store, calls, b: makeBroker({ bot, ws, guard: g, store, host, signal: new AbortController().signal, sessionId: 'sess-1' }) };
};
const untouched = (ws, fg, store, before) => {
  for (const r of ws.repos) assert.equal(refsOf(r), before[r.name], `${r.name}'s origin changed`);
  assert.equal(fg.calls.filter(([k]) => k === 'open').length, 0, 'a PR was opened');
  assert.equal(store.memory(), before.memory, 'the memory changed');
};
const snapshot = (ws, store) => ({ ...Object.fromEntries(ws.repos.map((r) => [r.name, refsOf(r)])), memory: store.memory() });

test('b4 the guard is asked with the host\'s facts: the product\'s repos and the default branch, never the session\'s', async () => {
  const { b, calls, ws } = brokerOf(prBot);
  const r = await b.submit({ kind: 'repo.write', repo: 'widget', branch: 'bot/tidy/one', files: [{ path: 'src/b.txt', content: 'b\n' }], message: 'add b' });
  assert.equal(r.ok, true, r.why);
  assert.deepEqual(calls[0], [{ kind: 'repo.write', repo: 'widget', branch: 'bot/tidy/one', default_branch: 'main' }, ws.product_repos]);
});

test('b4 each guard refusal is said and leaves nothing behind', async () => {
  const cases = [
    [readBot, { kind: 'repo.read', repo: 'gadget' }, /gadget is not one of the repos this bot watches/],
    [readBot, { kind: 'repo.write', repo: 'widget', branch: 'bot/look/a', files: [{ path: 'a', content: 'a' }], message: 'm' }, /may only read and report: it cannot write/],
    [readBot, { kind: 'pr.open', repo: 'widget', branch: 'bot/look/a', title: 't' }, /may only read and report: it cannot open a PR/],
    [prBot, { kind: 'repo.write', repo: 'gadget', branch: 'bot/tidy/a', files: [{ path: 'a', content: 'a' }], message: 'm' }, /gadget is not one of this bot's product's repos/],
    [prBot, { kind: 'pr.open', repo: 'gadget', branch: 'bot/tidy/a', title: 't' }, /gadget is not one of this bot's product's repos/],
    [prBot, { kind: 'pr.merge', repo: 'widget' }, /a bot never does this \(pr\.merge\)/],
    [prBot, { kind: 'pr.land', repo: 'widget' }, /a bot never does this \(pr\.land\)/],
    [prBot, { kind: 'pr.approve', repo: 'widget' }, /a bot never does this \(pr\.approve\)/],
    [prBot, { kind: 'backlog.edit', product: 'widget' }, /a bot never does this/],
    [prBot, { kind: 'backlog.propose', product: 'widget', route: 'lead', status: 'proposed' }, /proposes by its findings/],
    [prBot, { kind: 'card.ask' }, /files the card from what finish returns/],
    [prBot, { kind: 'report.write' }, /writes the report from what finish returns/],
    [prBot, { kind: 'outside', verb: 'http-get', target: 'https://example.invalid' }, /no action outside the box/],
    [prBot, { kind: 'mail.send', to: 'widget-lead' }, /unknown action 'mail\.send'/],
    [prBot, { kind: 'shell.exec', cmd: 'true' }, /unknown action 'shell\.exec'/],
    [prBot, { repo: 'widget' }, /a request is \{kind/],
  ];
  // a refusal changes nothing, so every case runs over one workspace
  const shared = workspace().ws;
  for (const [bot, req, why] of cases) {
    const { b, ws, fg, store } = brokerOf(bot, { ws: shared });
    const before = snapshot(ws, store);
    const r = await b.submit(req);
    assert.equal(r.ok, false, JSON.stringify(req));
    assert.match(r.why, why, JSON.stringify(req));
    untouched(ws, fg, store, before);
  }
});

test('b4 a forged scope, repo, branch, base or permission is refused and leaves nothing behind', async () => {
  const w = { kind: 'repo.write', repo: 'widget', branch: 'bot/tidy/fix', files: [{ path: 'src/a.txt', content: 'beta\n' }], message: 'm' };
  const cases = [
    [{ ...w, scope: { kind: 'product', workspace: 'alpha', product: 'gadget' } }, /'scope' is not the session's to give/],
    [{ ...w, product_repos: ['gadget'] }, /'product_repos' is not the session's to give/],
    [{ ...w, default_branch: 'release' }, /'default_branch' is not the session's/],
    [{ ...w, allow: true, owner: 'tidy' }, /'allow', 'owner' are not the session's/],
    [{ ...w, repo: 'elsewhere' }, /elsewhere is not a repo of workspace alpha/],
    [{ ...w, repo: '../gadget' }, /is not a repo of workspace alpha/],
    [{ ...w, branch: 'main' }, /only to its own branches, bot\/tidy or bot\/tidy\/<name> - not 'main'/],
    [{ ...w, branch: 'bot/other/fix' }, /not 'bot\/other\/fix'/],
    [{ ...w, branch: 'bot/tidy/../../main' }, /only to its own branches/],
    [{ ...w, branch: 'refs/heads/bot/tidy/x' }, /only to its own branches/],
    [{ ...w, repo: 'vendor' }, /vendor is read_only/],
    [{ ...w, repo: 'scratch' }, /does not go through a PR \(pr: none\)/],
    [{ ...w, files: [{ path: '../outside.txt', content: 'x' }] }, /not a plain path inside the repo/],
    [{ ...w, files: [{ path: '/etc/passwd', content: 'x' }] }, /relative to the repo/],
    [{ ...w, files: [{ path: '.github/workflows/ci.yml', content: 'x' }] }, /git's or CI's/],
    [{ ...w, files: [{ path: 'sub/.git/config', content: 'x' }] }, /git's or CI's/],
    [{ ...w, files: [{ path: 'link', content: 'x' }] }, /is a link/],
    [{ ...w, files: [{ path: 'src/a.txt', content: 'alpha\n' }] }, /changes nothing/],
    [{ ...w, files: [], delete: ['src/none.txt'] }, /is no file on main/],
    [{ ...w, message: 'two\nlines' }, /one line/],
    [{ kind: 'pr.open', repo: 'widget', branch: 'bot/tidy/fix', title: 't', base: 'release' }, /goes to widget's default branch \(main\), not 'release'/],
    [{ kind: 'pr.open', repo: 'widget', branch: 'main', title: 't' }, /opens PRs only from its own branches/],
    [{ kind: 'repo.read', repo: 'widget', path: '../gadget/README.md' }, /not a plain path/],
    [{ kind: 'memory.write', text: 'x', path: '/tmp/elsewhere' }, /'path' is not the session's/],
  ];
  const shared = workspace().ws;
  for (const [req, why] of cases) {
    // even a guard that allows everything: what the broker holds is its own
    for (const guard of [guardOf(prBot), () => ({ allow: true })]) {
      const { b, ws, fg, store } = brokerOf(prBot, { guard, ws: shared });
      const before = snapshot(ws, store);
      const r = await b.submit(req);
      assert.equal(r.ok, false, JSON.stringify(req));
      assert.match(r.why, why, JSON.stringify(req));
      untouched(ws, fg, store, before);
    }
  }
});

test('b4 a kind named like an object\'s own machinery is refused in words, as any unknown request', async () => {
  const { b, ws, fg, store } = brokerOf(prBot);
  const before = snapshot(ws, store);
  for (const kind of ['constructor', 'toString', '__proto__', 'hasOwnProperty']) {
    const r = await b.submit({ kind });
    assert.equal(r.ok, false, kind);
    assert.equal(typeof r.why, 'string', kind);
    assert.match(r.why, new RegExp(`unknown action '${kind}'`), kind);
  }
  untouched(ws, fg, store, before);
});

test('b4 a path a Mac or Windows filesystem would read as .git is refused by git itself, and nothing is pushed', async () => {
  const { b, ws, fg, store } = brokerOf(prBot);
  const before = snapshot(ws, store);
  for (const path of ['.git\u200c/config', 'sub/.g\u200dit/hooks/pre-commit', 'GIT~1/config', '.git./config', '.git /config']) {
    const r = await b.submit({ kind: 'repo.write', repo: 'widget', branch: 'bot/tidy/fix', files: [{ path, content: 'x' }], message: 'm' });
    assert.equal(r.ok, false, JSON.stringify(path));
    untouched(ws, fg, store, before);
  }
});

test('b4 a model cannot name its own kind, or a tool it was not given', async () => {
  const { ws } = workspace();
  const widget = ws.repos[0];
  const before = refsOf(widget);
  const store = openStore(tmp(), readBot.id);
  const write = { repo: 'widget', branch: 'bot/look/x', files: [{ path: 'a', content: 'a' }], message: 'm' };
  const gw = door([
    say([use('repo_read', { kind: 'repo.write', ...write }), use('merge_pr', { repo: 'widget', number: 1 }), use('repo_write', write), use('repo.write', write)]),
    finish([]),
  ]);
  // a read-only bot, whatever its guard: a write tool it was not handed is refused before the broker
  const s = await liveRuntime({ store, bot: readBot, host: hostOf({ ws, gw }), limits: fast }).start(specOf(readBot, store, { guard: () => ({ allow: true }) }));
  await s.done;
  const results = gw.messages()[1].body.messages.at(-1).content.map((c) => JSON.parse(c.content));
  assert.deepEqual(results.map((r) => r.ok), [false, false, false, false]);
  assert.match(results[0].why, /does not name its own kind/);
  assert.match(results[1].why, /no tool 'merge_pr' was given/);
  assert.match(results[2].why, /no tool 'repo_write' was given/);
  assert.match(results[3].why, /no tool 'repo\.write' was given/);
  assert.equal(refsOf(widget), before);
});

test('b4 reading is of the default branch as committed: files, folders, nothing uncommitted', async () => {
  const { b, ws } = brokerOf(readBot);
  writeFileSync(join(ws.repos[0].dir, 'secret.env'), 'not committed\n');
  const f = await b.submit({ kind: 'repo.read', repo: 'widget', path: 'src/a.txt' });
  assert.deepEqual(f.result && [f.result.text, f.result.ref], ['alpha\n', 'main']);
  const d = await b.submit({ kind: 'repo.read', repo: 'widget' });
  assert.deepEqual(d.result.entries.map((e) => e.name).sort(), ['.github', 'README.md', 'link', 'src']);
  const s = await b.submit({ kind: 'repo.read', repo: 'widget', path: 'secret.env' });
  assert.equal(s.ok, false);
  assert.match(s.why, /has no 'secret\.env' on main/);
});

test('b4 memory: the bot\'s own MEMORY.md only, replaced, within its size', async () => {
  const { b, store } = brokerOf(readBot);
  assert.equal((await b.submit({ kind: 'memory.write', text: 'skip the docs folder' })).ok, true);
  assert.equal(readFileSync(store.memoryPath, 'utf8'), 'skip the docs folder\n');
  const big = await b.submit({ kind: 'memory.write', text: 'x'.repeat(LIMITS.memoryBytes + 1) });
  assert.match(big.why, /at most/);
  assert.equal(readFileSync(store.memoryPath, 'utf8'), 'skip the docs folder\n');
});

// ---- a PR goes the normal route --------------------------------------------------------------------------------
test('b5 a bot\'s PR: a commit on its branch from the default branch, pushed, then opened to the default branch like any PR - never merged', async () => {
  const { b, ws, fg } = brokerOf(prBot);
  const widget = ws.repos[0];
  const main = git(widget.origin, 'rev-parse', 'refs/heads/main');
  const early = await b.submit({ kind: 'pr.open', repo: 'widget', branch: 'bot/tidy/fix', title: 'Tidy' });
  assert.match(early.why, /not on widget's origin: write to it first/);
  const w = await b.submit({ kind: 'repo.write', repo: 'widget', branch: 'bot/tidy/fix', files: [{ path: 'src/a.txt', content: 'beta\n' }], delete: ['README.md'], message: 'tidy a' });
  assert.equal(w.ok, true, w.why);
  assert.equal(git(widget.origin, 'rev-parse', 'refs/heads/bot/tidy/fix'), w.result.commit);
  assert.equal(git(widget.origin, 'rev-parse', `${w.result.commit}^`), main);
  assert.equal(git(widget.origin, 'show', `${w.result.commit}:src/a.txt`), 'beta');
  assert.match(git(widget.origin, 'log', '-1', '--format=%an%n%B', w.result.commit), /^bot tidy\ntidy a\n\nBot: tidy\nSession: sess-1/);
  assert.equal(git(widget.origin, 'rev-parse', 'refs/heads/main'), main, 'the default branch is never touched');
  // a second write continues the bot's branch, fast-forward
  const w2 = await b.submit({ kind: 'repo.write', repo: 'widget', branch: 'bot/tidy/fix', files: [{ path: 'src/c.txt', content: 'c\n' }], message: 'add c' });
  assert.equal(git(widget.origin, 'rev-parse', `${w2.result.commit}^`), w.result.commit);

  const pr = await b.submit({ kind: 'pr.open', repo: 'widget', branch: 'bot/tidy/fix', title: 'Tidy the widget', body: 'Why: it was untidy.', base: 'main' });
  assert.equal(pr.ok, true, pr.why);
  assert.deepEqual(pr.result, { repo: 'widget', number: 41, url: 'https://forge.invalid/pr/41', draft: false, base: 'main', head: 'bot/tidy/fix' });
  const [[, opened]] = fg.calls.filter(([k]) => k === 'open');
  assert.deepEqual([opened.workspace, opened.repo, opened.head, opened.base, opened.title], ['alpha', 'widget', 'bot/tidy/fix', 'main', '[bot tidy] Tidy the widget']);
  assert.match(opened.body, /^Why: it was untidy\.\n\n---\nOpened by the bot tidy .* a bot never merges it\.\n$/s);
  assert.deepEqual(fg.calls.map(([k]) => k), ['list', 'open'], 'only a list and an open reach the forge');
  const again = await b.submit({ kind: 'pr.open', repo: 'widget', branch: 'bot/tidy/fix', title: 'Again' });
  assert.match(again.why, /at most 1 PR a round/);
});

test('b5 one open PR per branch: a branch already in review is not opened again', async () => {
  const { b, ws, fg, store } = brokerOf(prBot);
  await b.submit({ kind: 'repo.write', repo: 'widget', branch: 'bot/tidy/fix', files: [{ path: 'src/a.txt', content: 'beta\n' }], message: 'tidy a' });
  fg.open.push({ repo: 'widget', head: 'bot/tidy/fix', number: 7 });
  const before = snapshot(ws, store);
  const r = await b.submit({ kind: 'pr.open', repo: 'widget', branch: 'bot/tidy/fix', title: 'Tidy' });
  assert.match(r.why, /already has an open PR \(#7\)/);
  untouched(ws, fg, store, before);
});

test('b5 a session writes and opens its PR through tools, and finishes with what it did', async () => {
  const { ws } = workspace();
  const store = openStore(tmp(), prBot.id);
  const fg = forge();
  const gw = door([
    say([use('repo_write', { repo: 'widget', branch: 'bot/tidy', files: [{ path: 'src/a.txt', content: 'gamma\n' }], message: 'tidy' })]),
    say([use('pr_open', { repo: 'widget', branch: 'bot/tidy', title: 'Tidy' })]),
    finish([{ id: 'pr', text: 'opened a PR to tidy src/a.txt' }]),
  ]);
  const s = await liveRuntime({ store, bot: prBot, host: hostOf({ ws, gw, fg }), limits: fast }).start(specOf(prBot, store));
  assert.deepEqual(await s.done, { findings: [{ id: 'pr', text: 'opened a PR to tidy src/a.txt' }] });
  assert.equal(git(ws.repos[0].origin, 'show', 'refs/heads/bot/tidy:src/a.txt'), 'gamma');
  assert.equal(fg.open.length, 1);
});

// ---- the host's facts, read by cel's own code ------------------------------------------------------------------
test('b6 host.sh workspace: the registry\'s checkout and workspace.yaml as cel reads them', () => {
  const d = tmp();
  const wsdir = join(d, 'alpha');
  mkdirSync(join(wsdir, 'repos'), { recursive: true });
  writeFileSync(join(wsdir, 'workspace.yaml'), [
    'name: alpha', 'kind: personal', 'policy: {pr: required}',
    'repos:', '  - {name: widget, prefix: W}', '  - {name: vendor, prefix: V, read_only: true}', '  - {name: scratch, prefix: S, pr: none}',
    'products:', '  - {name: widget, repos: [widget, vendor]}', '',
  ].join('\n'));
  const origin = repoFixture(d, 'seedrepo').origin;
  git(d, 'clone', '-q', origin, join(wsdir, 'repos', 'widget'));
  const reg = join(d, 'registry.yaml');
  writeFileSync(reg, `workspaces:\n  alpha:\n    path: ${wsdir}\n`);
  const env = { ...cleanEnv, CEL_REGISTRY: reg, XDG_DATA_HOME: join(d, 'data'), HOME: d };
  const run = (...a) => spawnSync('/bin/bash', [join(root, 'tools', 'bots', 'host.sh'), ...a], { env, encoding: 'utf8' });
  const r = run('workspace', 'alpha', 'widget');
  assert.equal(r.status, 0, r.stderr);
  const js = JSON.parse(r.stdout);
  assert.deepEqual(js.product_repos, ['widget', 'vendor']);
  assert.deepEqual(js.repos.map((x) => [x.name, x.read_only, x.pr, x.default_branch, !!x.origin]), [
    ['widget', false, 'required', 'main', true], ['vendor', true, 'required', null, false], ['scratch', false, 'none', null, false],
  ]);
  const bad = run('workspace', 'beta');
  assert.equal(bad.status, 1);
  assert.match(bad.stderr, /beta' is not in the registry/);
  assert.equal(bad.stdout, '');
  assert.match(run('workspace', 'alpha', 'nothing').stderr, /no product 'nothing'/);
});

test('b6 the bots used here are valid bots', () => {
  assert.deepEqual(validateBot(prBot), []);
  assert.deepEqual(validateBot(readBot), []);
});
