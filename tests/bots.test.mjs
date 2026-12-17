// Bots: the config check, the guard, a round with a fake runtime and gateway,
// the housekeeper over fixture repos, and the templates that ship.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync, spawnSync } from 'node:child_process';
import { validateBot } from '../tools/bots/config.mjs';
import { authorize } from '../tools/bots/guard.mjs';
import { openStore } from '../tools/bots/store.mjs';
import { runBot, heartbeat } from '../tools/bots/run.mjs';
import { housekeeperCheck } from '../tools/bots/housekeeper.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const base = {
  id: 'widget-watch', about: 'a stand-in', enabled: true, scope: { kind: 'box' }, watches: { repos: ['all'] },
  run: { mode: 'heartbeat', every_minutes: 30 }, may: 'read', cap: { per_run_usd: 0.1, per_day_usd: 0.3 },
  results: { to: 'report' }, instructions: 'look',
};
const fields = (bot) => validateBot(bot).map((b) => b.field);
const tmp = () => mkdtempSync(join(tmpdir(), 'bots-'));

// ---- a1: the config check, one per way of running ----
test('a1 a good bot of each way of running passes', () => {
  assert.deepEqual(validateBot(base), []);
  assert.deepEqual(validateBot({ ...base, run: { mode: 'scheduled', cron: '*/15 6-18 * * 1-5' } }), []);
  assert.deepEqual(validateBot({ ...base, run: { mode: 'triggered', on: ['pr_opened', 'main_ci_failed', 'release', 'issue_opened', 'card_answered', 'pr_updated'] } }), []);
});
test('a1 a bad scheduled bot is refused with run.cron named', () => {
  for (const cron of [undefined, '', '0 7 * *', '61 * * * *', '0 25 * * *', 'every day', '0 7 * * 9']) {
    assert.deepEqual(fields({ ...base, run: { mode: 'scheduled', cron } }), ['run.cron'], String(cron));
  }
  assert.deepEqual(fields({ ...base, run: { mode: 'scheduled', cron: '0 7 * * *', every_minutes: 5 } }), ['run.every_minutes']);
});
test('a1 a bad heartbeat bot is refused with run.every_minutes named', () => {
  for (const n of [undefined, 0, -5, 1.5, '30']) assert.deepEqual(fields({ ...base, run: { mode: 'heartbeat', every_minutes: n } }), ['run.every_minutes'], String(n));
});
test('a1 a bad triggered bot is refused with run.on named', () => {
  assert.deepEqual(fields({ ...base, run: { mode: 'triggered' } }), ['run.on']);
  assert.deepEqual(fields({ ...base, run: { mode: 'triggered', on: [] } }), ['run.on']);
  assert.deepEqual(fields({ ...base, run: { mode: 'triggered', on: ['pr_opened', 'a_full_moon'] } }), ['run.on']);
  assert.match(validateBot({ ...base, run: { mode: 'triggered', on: ['a_full_moon'] } })[0].why, /a_full_moon/);
});
test('a1 other bad fields are each named', () => {
  assert.deepEqual(fields({ ...base, id: 'Bad Name' }), ['id']);
  assert.deepEqual(fields({ ...base, run: { mode: 'sometimes' } }), ['run.mode']);
  assert.deepEqual(fields({ ...base, scope: { kind: 'product', workspace: 'w' } }), ['scope.product']);
  assert.deepEqual(fields({ ...base, scope: { kind: 'workspace' } }), ['scope.workspace']);
  assert.deepEqual(fields({ ...base, scope: { kind: 'planet' } }), ['scope.kind']);
  assert.deepEqual(fields({ ...base, watches: {} }), ['watches']);
  assert.deepEqual(fields({ ...base, watches: { urls: ['ftp://x.invalid'] } }), ['watches.urls']);
  assert.deepEqual(fields({ ...base, may: 'everything' }), ['may']);
  assert.deepEqual(fields({ ...base, may: 'propose' }), ['may']); // box scope has no lead
  assert.deepEqual(fields({ ...base, outside: ['anything'] }), ['outside']);
  assert.deepEqual(fields({ ...base, cap: { per_run_usd: 1, per_day_usd: 0.5 } }), ['cap.per_run_usd']);
  assert.deepEqual(fields({ ...base, cap: { per_run_usd: 0.1 } }), ['cap.per_day_usd']);
  assert.deepEqual(fields({ ...base, cap: undefined }), ['cap']);
  assert.deepEqual(fields({ ...base, results: { to: 'backlog' } }), ['results.to']);
  assert.deepEqual(fields({ ...base, results: { to: 'tweet' } }), ['results.to']);
  assert.deepEqual(fields({ ...base, instructions: undefined }), ['instructions']);
  assert.deepEqual(fields({ ...base, wat: 1 }), ['wat']);
  assert.deepEqual(fields({ ...base, params: { idle_pr_days: 0 } }), ['params.idle_pr_days']);
});
test('a1 cel bot validate refuses a bad file with its field named, and passes a good one', () => {
  const d = tmp();
  const run = (file) => spawnSync(join(root, 'bin/cel'), ['bot', 'validate', file], { encoding: 'utf8', env: { ...process.env, CEL_ROOT: root } });
  const w = (name, o) => { const f = join(d, name); execFileSync('sh', ['-c', `printf '%s' '${JSON.stringify(o)}' > ${f}`]); return f; };
  const good = run(w('widget-watch.yaml', base));
  assert.equal(good.status, 0, good.stdout + good.stderr);
  const bad = run(w('widget-watch.yaml', { ...base, run: { mode: 'heartbeat' } }));
  assert.equal(bad.status, 1);
  assert.match(bad.stdout, /run\.every_minutes: required/);
});

// ---- a6, a7: the templates ----
const templates = () => readdirSync(join(root, 'templates/bots')).filter((f) => f.endsWith('.yaml')).map((f) => {
  const bot = JSON.parse(execFileSync('yq', ['-c', '.', join(root, 'templates/bots', f)], { encoding: 'utf8' }));
  return { f, bot };
});
test('a6 one disabled template per kind, each valid, each with least permission and a small cap', () => {
  const t = templates();
  assert.deepEqual(t.map((x) => x.bot.id).sort(), ['content-pipeline', 'docs', 'housekeeper', 'live-app-tester', 'pr-cleanup', 'research', 'security']);
  for (const { f, bot } of t) {
    assert.equal(f, `${bot.id}.yaml`);
    assert.deepEqual(validateBot(bot), [], bot.id);
    assert.equal(bot.enabled, false, `${bot.id} ships disabled`);
    assert.equal(bot.may, 'read', `${bot.id} needs no more than read`);
    assert.ok(bot.cap.per_day_usd <= 2, `${bot.id} has a small cap`);
    assert.ok(bot.run && bot.instructions, bot.id);
  }
  // the content bot acts outside the box only once the owner names what
  const content = t.find((x) => x.bot.id === 'content-pipeline').bot;
  assert.deepEqual(content.outside, []);
  assert.equal(authorize(content, { kind: 'outside', verb: 'post', target: 'https://blog.example.invalid/x' }).allow, false);
});
test('a7 the housekeeper template: hourly, read-only, cheapest model, $0.05 a run, $0.50 a day, one report page', () => {
  const h = templates().find((x) => x.bot.id === 'housekeeper').bot;
  assert.deepEqual([h.run.mode, h.run.every_minutes, h.may, h.model, h.cap.per_run_usd, h.cap.per_day_usd, h.results.to, h.scope.kind, h.watches.repos], ['heartbeat', 60, 'read', 'cheapest', 0.05, 0.5, 'report', 'box', ['all']]);
});

// ---- a7: the housekeeper over fixture repos ----
const NOW = Date.parse('2026-12-17T12:00:00Z');
const ago = (d) => new Date(NOW - d * 86400000).toISOString();
const fixture = () => {
  const repos = [{ ws: 'alpha', repo: 'widget', default_branch: 'main' }, { ws: 'beta', repo: 'gadget', default_branch: 'main' }];
  return {
    repos: async () => repos,
    openPrs: async (r) => (r.repo === 'widget'
      ? [{ number: 1, title: 'old one', updatedAt: ago(3), branch: 'w-1' }, { number: 2, title: 'fresh', updatedAt: ago(1), branch: 'w-2' }, { number: 3, title: 'old draft', updatedAt: ago(9), draft: true, branch: 'w-3' }, { number: 4, title: 'exactly two days', updatedAt: ago(2), branch: 'w-4' }]
      : []),
    branches: async (r) => (r.repo === 'widget'
      ? [{ name: 'main', lastCommitAt: ago(90) }, { name: 'w-1', lastCommitAt: ago(40) }, { name: 'dead-end', lastCommitAt: ago(30) }, { name: 'recent', lastCommitAt: ago(2) }]
      : [{ name: 'gone', lastCommitAt: ago(60) }]),
    mainCi: async (r) => (r.repo === 'gadget' ? 'failing' : 'green'),
    cards: async () => [{ id: 'c1', title: 'pick a name', createdAt: ago(5) }, { id: 'c2', title: 'new card', createdAt: ago(1) }],
  };
};
test('a7 the housekeeper finds idle PRs, stale branches, red main and old cards - and nothing else', async () => {
  const got = await housekeeperCheck({ readers: fixture(), now: () => NOW })();
  assert.deepEqual(got.map((f) => f.id), [
    'branch-stale:alpha/widget:dead-end', 'branch-stale:beta/gadget:gone', 'card-old:c1', 'main-red:beta/gadget', 'pr-idle:alpha/widget#1',
  ]);
  assert.match(got.find((f) => f.id === 'pr-idle:alpha/widget#1').text, /no change for 3 days/);
});

// ---- a2, a4: a round with a fake runtime and a fake gateway ----
const rig = (over = {}) => {
  const store = openStore(tmp(), 'widget-watch');
  const specs = []; const spend = new Map(); const reports = []; const notices = []; let n = 0;
  const runtime = {
    start: async (spec) => {
      const id = `s${++n}`; specs.push(spec);
      let stop; const stopped = new Promise((r) => { stop = r; });
      const script = over.script ? over.script(id, spec, spend) : async () => ({ report: 'all good' });
      return { id, done: Promise.race([script(), stopped.then((why) => { throw new Error(`stopped: ${why}`); })]), stop: async (why) => stop(why) };
    },
  };
  const gateway = { spent: async (id) => spend.get(id) || 0 };
  const sinks = { report: async (_b, text, at) => { reports.push(text); return `page:${at}`; }, notice: async (_b, t) => { notices.push(t); }, card: async (_b, t) => { reports.push(t); return 'card:1'; }, propose: async (_b, items) => { reports.push(items); return 'items:1'; } };
  return { store, specs, spend, reports, notices, runtime, gateway, sinks, args: (bot, extra = {}) => ({ bot, store, runtime, gateway, sinks, pollMs: 1, sleep: (ms) => new Promise((r) => setTimeout(r, Math.min(ms, 2))), ...extra }) };
};
test('a2 each round is a fresh session with the bot\'s memory file, billing its workspace pool', async () => {
  const r = rig();
  const bot = { ...base, scope: { kind: 'workspace', workspace: 'alpha' }, instructions: 'look at things' };
  await runBot({ ...r.args(bot), now: () => NOW });
  await runBot({ ...r.args(bot), now: () => NOW + 3600000 });
  assert.equal(r.specs.length, 2);
  assert.notEqual(r.specs[0].memoryPath, undefined);
  assert.equal(r.specs[0].memoryPath, r.store.memoryPath);
  assert.equal(r.specs[0].fresh, true);
  assert.equal(r.specs[0].pool, 'alpha');
  assert.match(readFileSync(r.store.memoryPath, 'utf8'), /memory/);
  assert.equal(r.specs[0].instructions, 'look at things');
});
test('a2 a round stops when it reaches its per-run cap', async () => {
  const r = rig({ script: (id, _s, spend) => async () => { spend.set(id, 0.04); await new Promise((res) => setTimeout(res, 5)); spend.set(id, 0.12); await new Promise((res) => setTimeout(res, 500)); return { report: 'late' }; } });
  const bot = { ...base, cap: { per_run_usd: 0.1, per_day_usd: 0.3 } };
  const row = await runBot({ ...r.args(bot), now: () => NOW });
  assert.equal(row.outcome, 'capped');
  assert.equal(row.spent, 0.12);
  assert.equal(r.reports.length, 0);
  assert.equal(r.specs[0].maxUsd, 0.1);
});
test('a2 a bot past its daily cap runs no more that day and says so once', async () => {
  const r = rig({ script: (id, _s, spend) => async () => { spend.set(id, 0.09); return { findings: [{ id: `f${id}`, text: 'x' }] }; } });
  const bot = { ...base, cap: { per_run_usd: 0.1, per_day_usd: 0.2 } };
  const rows = [];
  for (let i = 0; i < 5; i++) rows.push((await runBot({ ...r.args(bot), now: () => NOW + i * 1000 })).outcome);
  // two rounds spend $0.18; the third is allowed only $0.02 more; then the day is spent
  assert.deepEqual(rows.slice(0, 2), ['reported', 'reported']);
  assert.equal(r.specs[2].maxUsd, 0.02);
  assert.deepEqual(rows.slice(3), ['daily-cap', 'daily-cap']);
  assert.equal(r.specs.length, 3);
  assert.equal(r.notices.length, 1);
  assert.match(r.notices[0], /daily cap/);
  // the next day it runs again
  const next = await runBot({ ...r.args(bot), now: () => NOW + 86400000 });
  assert.equal(next.outcome, 'reported');
});
test('a2 the owner\'s stop holds: before a round, in the middle of one, and against a run by hand', async () => {
  const r = rig({ script: () => async () => { await new Promise((res) => setTimeout(res, 300)); return { report: 'x' }; } });
  const mid = runBot({ ...r.args(base), now: () => NOW });
  await new Promise((res) => setTimeout(res, 20));
  r.store.stop(true);
  assert.equal((await mid).outcome, 'stopped');
  assert.equal((await runBot({ ...r.args(base), trigger: 'schedule' })).outcome, 'stopped');
  assert.equal((await runBot({ ...r.args(base), trigger: 'manual' })).outcome, 'stopped');
  assert.equal(r.specs.length, 1);
});
test('a2 a bot that is off is not run by its schedule, but can be run once by hand', async () => {
  const r = rig();
  const off = { ...base, enabled: false };
  assert.equal((await runBot({ ...r.args(off), trigger: 'schedule' })).outcome, 'off');
  assert.equal((await runBot({ ...r.args(off), trigger: 'manual' })).outcome, 'reported');
});
test('a2 a heartbeat starts the next round only after the last one ends, and not after a stop', async () => {
  const r = rig();
  const log = [];
  let live = 0; let overlap = false;
  const round = async () => { live++; overlap = overlap || live > 1; log.push('start'); await new Promise((res) => setTimeout(res, 10)); log.push('end'); live--; if (log.length >= 6) r.store.stop(true); };
  const rounds = await heartbeat({ bot: base, store: r.store, round, sleep: async (ms) => { log.push(`wait ${ms}`); } });
  assert.equal(overlap, false);
  assert.deepEqual(log.slice(0, 4), ['start', 'end', 'wait 1800000', 'start']);
  assert.equal(rounds, 3);
});
test('a4 an unchanged run says nothing; a changed run reports once', async () => {
  let facts = [{ id: 'a', text: 'A is wrong' }];
  const r = rig();
  const bot = { ...base, check: 'housekeeper' };
  const checks = { housekeeper: async () => facts };
  const go = (i) => runBot({ ...r.args(bot), checks, now: () => NOW + i * 3600000 });
  assert.equal((await go(0)).outcome, 'reported');
  assert.equal((await go(1)).outcome, 'unchanged');
  assert.equal((await go(2)).outcome, 'unchanged');
  assert.equal(r.reports.length, 1);
  assert.equal(r.specs.length, 1, 'an unchanged round starts no session and spends nothing');
  facts = [{ id: 'a', text: 'A is wrong' }, { id: 'b', text: 'B is wrong' }];
  assert.equal((await go(3)).outcome, 'reported');
  assert.equal((await go(4)).outcome, 'unchanged');
  assert.equal(r.reports.length, 2);
  facts = [];
  assert.equal((await go(5)).outcome, 'reported', 'all clear is a change too');
  assert.equal((await go(6)).outcome, 'unchanged');
});
test('a4 results go where the bot says: a report page, proposed items, or one card', async () => {
  const items = [{ id: 'i1', text: 'fix one' }, { id: 'i2', text: 'fix two' }];
  const checks = { housekeeper: async () => items };
  const r1 = rig(); const row1 = await runBot({ ...r1.args({ ...base, check: 'housekeeper' }), checks, now: () => NOW });
  assert.match(row1.reported, /^page:/);
  const r2 = rig(); const row2 = await runBot({ ...r2.args({ ...base, check: 'housekeeper', results: { to: 'card' } }), checks, now: () => NOW });
  assert.equal(row2.reported, 'card:1'); assert.equal(r2.reports.length, 1);
  const r3 = rig(); const prod = { ...base, check: 'housekeeper', scope: { kind: 'product', workspace: 'alpha', product: 'widget' }, may: 'propose', results: { to: 'backlog' } };
  assert.deepEqual(validateBot(prod), []);
  const row3 = await runBot({ ...r3.args(prod), checks, now: () => NOW });
  assert.equal(row3.reported, 'items:1');
  assert.deepEqual(r3.reports[0].map((i) => [i.title, i.status]), [['fix one', 'proposed'], ['fix two', 'proposed']]);
});

// ---- a3: what a bot may do is enforced ----
const product = { ...base, scope: { kind: 'product', workspace: 'alpha', product: 'widget' }, watches: { repos: ['widget'] } };
const readOnly = { ...product, may: 'read' };
const proposer = { ...product, may: 'propose', results: { to: 'backlog' } };
const opener = { ...product, may: 'pr' };
const w = { kind: 'repo.write', repo: 'widget', branch: 'bot/x', default_branch: 'main' };
const pr = { kind: 'pr.open', repo: 'widget', branch: 'bot/x', base: 'main' };
const prop = { kind: 'backlog.propose', product: 'widget', route: 'lead', status: 'proposed' };
test('a3 a read-only bot cannot write to a repo, open a PR or add an item; it can read what it watches', () => {
  assert.equal(authorize(readOnly, { kind: 'repo.read', repo: 'widget' }).allow, true);
  assert.equal(authorize(readOnly, { kind: 'repo.read', repo: 'other' }).allow, false);
  for (const a of [w, pr, prop]) { const g = authorize(readOnly, a); assert.equal(g.allow, false, a.kind); assert.ok(g.why); }
});
test('a3 a bot that may propose adds only proposed items, to its own product, through the lead; it cannot write or open a PR', () => {
  assert.equal(authorize(proposer, prop).allow, true);
  assert.equal(authorize(proposer, { ...prop, status: 'ready' }).allow, false);
  assert.equal(authorize(proposer, { ...prop, route: 'direct' }).allow, false);
  assert.equal(authorize(proposer, { ...prop, product: 'other' }).allow, false);
  assert.equal(authorize(proposer, { kind: 'backlog.edit', product: 'widget' }).allow, false);
  assert.equal(authorize(proposer, w).allow, false);
  assert.equal(authorize(proposer, pr).allow, false);
});
test('a3 a bot that may open PRs does so from a branch, and never lands or merges', () => {
  assert.equal(authorize(opener, w).allow, true);
  assert.equal(authorize(opener, pr).allow, true);
  assert.equal(authorize(opener, { ...w, branch: 'main' }).allow, false);
  assert.equal(authorize(opener, { ...pr, branch: 'main' }).allow, false);
  assert.equal(authorize(opener, { ...w, repo: 'other' }).allow, false);
  for (const kind of ['pr.land', 'pr.merge', 'pr.approve']) assert.equal(authorize(opener, { kind, repo: 'widget', number: 1 }).allow, false, kind);
});
test('a3 nothing acts outside the box unless the owner allowed that exact action', () => {
  const out = { ...readOnly, outside: ['http-get:https://app.example.invalid/health'] };
  assert.equal(authorize(out, { kind: 'outside', verb: 'http-get', target: 'https://app.example.invalid/health' }).allow, true);
  assert.equal(authorize(out, { kind: 'outside', verb: 'http-get', target: 'https://app.example.invalid/admin' }).allow, false);
  assert.equal(authorize(out, { kind: 'outside', verb: 'post', target: 'https://app.example.invalid/health' }).allow, false);
  assert.equal(authorize(readOnly, { kind: 'outside', verb: 'http-get', target: 'https://app.example.invalid/health' }).allow, false);
  assert.equal(authorize(opener, { kind: 'mystery' }).allow, false);
});
test('a3 the launch hands the session only the guard: a read-only session\'s write is refused through it', async () => {
  let verdicts;
  const r = rig({ script: (_id, spec) => async () => { verdicts = [w, pr, prop].map((a) => spec.guard(a).allow); return { report: 'x' }; } });
  await runBot({ ...r.args(readOnly), now: () => NOW });
  assert.deepEqual(verdicts, [false, false, false]);
  assert.deepEqual(r.specs[0].grants, ['repo.read', 'report.write']);
});
