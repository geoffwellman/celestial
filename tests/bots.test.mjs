// Bots: the config check, the guard, a round with a fake runtime and gateway,
// the housekeeper over fixture repos, and the templates that ship.
import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, readdirSync, existsSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname, basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync, spawnSync, spawn } from 'node:child_process';
import { validateBot } from '../tools/bots/config.mjs';
import { authorize } from '../tools/bots/guard.mjs';
import { openStore } from '../tools/bots/store.mjs';
import { runBot, heartbeat } from '../tools/bots/run.mjs';
import { housekeeperCheck } from '../tools/bots/housekeeper.mjs';
import { tryLock } from '../tools/bots/lock.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const base = {
  id: 'widget-watch', about: 'a stand-in', enabled: true, scope: { kind: 'box', workspace: 'alpha' }, watches: { repos: ['all'] },
  run: { mode: 'heartbeat', every_minutes: 30 }, may: 'read', cap: { per_run_usd: 0.1, per_day_usd: 0.3 },
  results: { to: 'report' }, instructions: 'look',
};
const fields = (bot) => validateBot(bot).map((b) => b.field);
// THE SCRATCH FOLDERS THIS FILE MAKES ARE REMOVED WHEN IT ENDS: under tests/run.sh they sit in the run's own
// folder, and run on their own they would be left in ~/.cache/cel-tmp for cel gc (lib/..., rust/crates/cel-gc/src/scratch.rs).
const made = [];
after(() => { for (const d of made) rmSync(d, { recursive: true, force: true }); });
const tmp = () => { const d = mkdtempSync(join(tmpdir(), 'cel-test-bots-')); made.push(d); return d; };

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
  assert.deepEqual(fields({ ...base, scope: { kind: 'planet', workspace: 'w' } }), ['scope.kind']);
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

// ---- the templates ----
const templates = () => readdirSync(join(root, 'templates/bots')).filter((f) => f.endsWith('.yaml')).map((f) => {
  const bot = JSON.parse(execFileSync('yq', ['-c', '.', join(root, 'templates/bots', f)], { encoding: 'utf8' }));
  return { f, bot };
});
test('templates: one disabled template per kind, each valid, each with least permission and a small cap', () => {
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
test('templates: the housekeeper template: hourly, read-only, cheapest model, $0.05 a run, $0.50 a day, one report page', () => {
  const h = templates().find((x) => x.bot.id === 'housekeeper').bot;
  assert.deepEqual([h.run.mode, h.run.every_minutes, h.may, h.model, h.cap.per_run_usd, h.cap.per_day_usd, h.results.to, h.scope.kind, h.watches.repos], ['heartbeat', 60, 'read', 'cheapest', 0.05, 0.5, 'report', 'box', ['all']]);
});

// ---- the housekeeper over fixture repos ----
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
test('housekeeper: the housekeeper finds idle PRs, stale branches, red main and old cards - and nothing else', async () => {
  const got = await housekeeperCheck({ readers: fixture(), now: () => NOW })();
  assert.deepEqual(got.map((f) => f.id), [
    'branch-stale:alpha/widget:dead-end', 'branch-stale:beta/gadget:gone', 'card-old:c1', 'main-red:beta/gadget', 'pr-idle:alpha/widget#1',
  ]);
  assert.match(got.find((f) => f.id === 'pr-idle:alpha/widget#1').text, /no change for over 3 days/);
});

// ---- a round with a fake runtime and a fake gateway ----
const rig = (over = {}) => {
  const store = over.store || openStore(tmp(), 'widget-watch');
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
test('round: each round is a fresh session with the bot\'s memory file, billing its workspace pool', async () => {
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
test('round: a round stops when it reaches its per-run cap', async () => {
  const r = rig({ script: (id, _s, spend) => async () => { spend.set(id, 0.04); await new Promise((res) => setTimeout(res, 5)); spend.set(id, 0.12); await new Promise((res) => setTimeout(res, 500)); return { report: 'late' }; } });
  const bot = { ...base, cap: { per_run_usd: 0.1, per_day_usd: 0.3 } };
  const row = await runBot({ ...r.args(bot), now: () => NOW });
  assert.equal(row.outcome, 'capped');
  assert.equal(row.spent, 0.12);
  assert.equal(r.reports.length, 0);
  assert.equal(r.specs[0].maxUsd, 0.1);
});
test('round: a bot past its daily cap runs no more that day and says so once', async () => {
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
test('round: the owner\'s stop holds: before a round, in the middle of one, and against a run by hand', async () => {
  const r = rig({ script: () => async () => { await new Promise((res) => setTimeout(res, 300)); return { report: 'x' }; } });
  const mid = runBot({ ...r.args(base), now: () => NOW });
  await new Promise((res) => setTimeout(res, 20));
  r.store.stop(true);
  assert.equal((await mid).outcome, 'stopped');
  assert.equal((await runBot({ ...r.args(base), trigger: 'schedule' })).outcome, 'stopped');
  assert.equal((await runBot({ ...r.args(base), trigger: 'manual' })).outcome, 'stopped');
  assert.equal(r.specs.length, 1);
});
test('round: a bot that is off is not run by its schedule, but can be run once by hand', async () => {
  const r = rig();
  const off = { ...base, enabled: false };
  assert.equal((await runBot({ ...r.args(off), trigger: 'schedule' })).outcome, 'off');
  assert.equal((await runBot({ ...r.args(off), trigger: 'manual' })).outcome, 'reported');
});
test('round: a heartbeat starts the next round only after the last one ends, and not after a stop', async () => {
  const r = rig();
  const log = [];
  let live = 0; let overlap = false;
  const round = async () => { live++; overlap = overlap || live > 1; log.push('start'); await new Promise((res) => setTimeout(res, 10)); log.push('end'); live--; if (log.length >= 6) r.store.stop(true); };
  const rounds = await heartbeat({ bot: base, store: r.store, round, sleep: async (ms) => { log.push(`wait ${ms}`); } });
  assert.equal(overlap, false);
  assert.deepEqual(log.slice(0, 4), ['start', 'end', 'wait 1800000', 'start']);
  assert.equal(rounds, 3);
});
test('report on change: an unchanged run says nothing; a changed run reports once', async () => {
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
test('report on change: results go where the bot says: a report page, proposed items, or one card', async () => {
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
const opener = { ...product, may: 'pr', product_repos: ['widget'] };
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

// ---- review fixes ----
test('a3 a product bot that watches "all" writes and opens PRs only in its own product\'s repos, and fails closed with none named', () => {
  const wide = { ...opener, watches: { repos: ['all'] }, product_repos: ['widget'] };
  const { product_repos: _launch, ...declared } = wide;
  assert.deepEqual(validateBot(declared), []);
  assert.equal(authorize(wide, { ...w, repo: 'gadget' }).allow, false);
  assert.equal(authorize(wide, { ...pr, repo: 'celestial' }).allow, false);
  assert.equal(authorize(wide, w).allow, true);
  assert.equal(authorize(wide, pr).allow, true);
  // reading follows watches
  assert.equal(authorize(wide, { kind: 'repo.read', repo: 'gadget' }).allow, true);
  const none = { ...wide, product_repos: undefined };
  assert.equal(authorize(none, w).allow, false);
  assert.equal(authorize(none, pr).allow, false);
  assert.equal(authorize({ ...wide, product_repos: [] }, w).allow, false);
  // a repo only watched by name is read, not written
  assert.equal(authorize({ ...opener, product_repos: ['widget'], watches: { repos: ['widget', 'gadget'] } }, { ...w, repo: 'gadget' }).allow, false);
});
test('round: an unreadable state file is not a cleared stop: the round fails and the file is left as it was', async () => {
  const r = rig();
  r.store.stop(true);
  const file = join(r.store.dir, 'state.json');
  writeFileSync(file, readFileSync(file, 'utf8').slice(0, 5));
  const torn = readFileSync(file, 'utf8');
  const row = await runBot({ ...r.args(base), trigger: 'scheduled', now: () => NOW });
  assert.equal(row.outcome, 'failed');
  assert.match(row.said, /state unreadable/);
  assert.equal(r.specs.length, 0);
  assert.equal(readFileSync(file, 'utf8'), torn);
  assert.throws(() => r.store.stop(false), /unreadable/);
  assert.equal(readFileSync(file, 'utf8'), torn);
});
test('round: two writers at once both land their spend', async () => {
  const dir = tmp();
  const script = `import { openStore } from '${join(root, 'tools/bots/store.mjs')}'; const s = openStore(process.argv[1], 'b'); for (let i = 0; i < 40; i++) s.update((x) => { x.days.d = { spent: (x.days.d ? x.days.d.spent : 0) + 1 }; });`;
  const run = () => new Promise((res) => spawn(process.execPath, ['--input-type=module', '-e', script, dir]).on('close', res));
  await Promise.all([run(), run(), run()]);
  assert.equal(openStore(dir, 'b').state().days.d.spent, 120);
});
test('cel bot list shows a file with no usable id as its name and (invalid), and the rest still list', () => {
  const dir = tmp();
  writeFileSync(join(dir, 'good.yaml'), 'id: good\nabout: x\nenabled: false\nscope: {kind: box, workspace: alpha}\nwatches: {repos: [all]}\nrun: {mode: heartbeat, every_minutes: 5}\nmay: read\ncap: {per_run_usd: 0.1, per_day_usd: 0.2}\nresults: {to: report}\ninstructions: look\n');
  writeFileSync(join(dir, 'noid.yaml'), 'about: no id here\n');
  writeFileSync(join(dir, 'numid.yaml'), 'id: 5\n');
  writeFileSync(join(dir, 'broken.yaml'), 'a: [unclosed\n');
  const run = (...a) => spawnSync(process.execPath, [join(root, 'tools/bots/cli.mjs'), 'list', ...a], { encoding: 'utf8', env: { ...process.env, CEL_BOTS_DIR: dir } });
  const p = run();
  assert.equal(p.status, 0, p.stderr);
  assert.match(p.stdout, /^good /m);
  for (const f of ['noid.yaml', 'numid.yaml', 'broken.yaml']) assert.match(p.stdout, new RegExp(`${f}.*\\(invalid`));
  const j = JSON.parse(run('--json').stdout);
  assert.deepEqual(j.map((x) => [x.file ? basename(x.file) : x.id, x.valid]).sort(), [['broken.yaml', false], ['good.yaml', true], ['noid.yaml', false], ['numid.yaml', false]]);
});
test('housekeeper: a PR idle 2.9 days is over 2 days; 2 days exactly is not; the text floors', async () => {
  const f = fixture();
  const prs = f.openPrs;
  f.openPrs = async (r) => (r.repo === 'widget' ? [{ number: 7, title: 'x', updatedAt: ago(2.9), branch: 'a' }, { number: 8, title: 'y', updatedAt: ago(2), branch: 'b' }] : prs(r));
  const got = await housekeeperCheck({ readers: f, now: () => NOW })();
  const x = got.find((g) => g.id === 'pr-idle:alpha/widget#7');
  assert.ok(x); assert.match(x.text, /over 2 days/);
  assert.ok(!got.find((g) => g.id === 'pr-idle:alpha/widget#8'));
  const stale = { ...f, branches: async () => [{ name: 'old', lastCommitAt: ago(14.5) }, { name: 'edge', lastCommitAt: ago(14) }] };
  const b = await housekeeperCheck({ readers: stale, now: () => NOW })();
  assert.ok(b.find((g) => g.id.endsWith(':old')) && !b.find((g) => g.id.endsWith(':edge')));
});
test('a bot with no workspace to bill is refused, a box bot included', () => {
  assert.deepEqual(fields({ ...base, scope: { kind: 'box' } }), ['scope.workspace']);
  for (const { bot } of templates()) assert.ok(bot.scope.workspace, bot.id);
});
test('round: when the findings clear, the report says so', async () => {
  const r = rig({ script: () => async () => ({ findings: [{ id: 'a', text: 'a' }] }) });
  await runBot({ ...r.args(base), now: () => NOW });
  const r2 = rig({ store: r.store, script: () => async () => ({ findings: [] }) });
  const row = await runBot({ ...r2.args(base), now: () => NOW });
  assert.equal(row.outcome, 'reported');
  assert.equal(r2.reports.at(-1), 'nothing to report');
});

// ---- the owner's add names the workspace the bot belongs to ----
// a registry of two workspaces, a bots folder and a state folder of the test's own: nothing of the box is read or written
const addRig = () => {
  const dir = tmp();
  const registry = join(dir, 'registry.yaml');
  writeFileSync(registry, 'workspaces:\n  alpha: {path: /tmp/alpha}\n  beta: {path: /tmp/beta}\n');
  // the owner's terminal: no agent's marks inherited from the box these tests run on
  const inherited = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('CEL_')));
  const env = { ...inherited, HOME: dir, CEL_REGISTRY: registry, CEL_BOTS_DIR: join(dir, 'bots'), CEL_BOTS_STATE_DIR: join(dir, 'state'), CEL_ROLE: '', CEL_ROLE_FILE: '' };
  const add = (args) => spawnSync(process.execPath, [join(root, 'tools', 'bots', 'cli.mjs'), 'add', ...args], { encoding: 'utf8', env });
  const declared = (id) => JSON.parse(execFileSync('yq', ['-c', '.', join(dir, 'bots', `${id}.yaml`)], { encoding: 'utf8' }));
  return { dir, add, declared, env };
};
test('add: a template with no --workspace is refused, the flag is named, and nothing is written', () => {
  const rig = addRig();
  const r = rig.add(['housekeeper']);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /--workspace/);
  assert.equal(existsSync(join(rig.dir, 'bots', 'housekeeper.yaml')), false);
});
test('add: a template with --workspace is added off, billing that workspace', () => {
  const rig = addRig();
  const r = rig.add(['housekeeper', '--workspace', 'beta']);
  assert.equal(r.status, 0, r.stderr);
  const bot = rig.declared('housekeeper');
  assert.equal(bot.enabled, false);
  assert.deepEqual(bot.scope, { kind: 'box', workspace: 'beta' });
});
test('add: an unregistered workspace is refused with the registered ones listed, and nothing is written', () => {
  const rig = addRig();
  const r = rig.add(['housekeeper', '--workspace', 'gamma']);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /gamma/);
  assert.match(r.stderr, /alpha, beta|beta, alpha/);
  assert.equal(existsSync(join(rig.dir, 'bots', 'housekeeper.yaml')), false);
});
test('add: a bad workspace name is refused by the same check that refuses a bot\'s scope workspace', () => {
  const rig = addRig();
  const r = rig.add(['housekeeper', '--workspace', 'bad name']);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /scope\.workspace/);
});
test('add: a file that already names a real workspace adds without the flag', () => {
  const rig = addRig();
  const text = readFileSync(join(root, 'templates', 'bots', 'housekeeper.yaml'), 'utf8').replace('workspace: my-workspace', 'workspace: beta');
  const path = join(rig.dir, 'mine.yaml');
  writeFileSync(path, text);
  const r = rig.add([path]);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(rig.declared('housekeeper').scope.workspace, 'beta');
});
test('add: a file that names an unregistered workspace, a template by its path included, is refused without the flag', () => {
  const rig = addRig();
  const r = rig.add([join(root, 'templates', 'bots', 'housekeeper.yaml')]);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /my-workspace/);
  assert.match(r.stderr, /--workspace/);
  assert.equal(existsSync(join(rig.dir, 'bots', 'housekeeper.yaml')), false);
});
test('add: a comment that says workspace: above the scope is left alone, and the file keeps its comments', () => {
  const rig = addRig();
  const path = join(rig.dir, 'mine.yaml');
  const text = readFileSync(join(root, 'templates', 'bots', 'housekeeper.yaml'), 'utf8');
  writeFileSync(path, `# set workspace: below\n${text}`);
  const r = rig.add([path, '--workspace', 'beta']);
  assert.equal(r.status, 0, r.stderr);
  const saved = readFileSync(join(rig.dir, 'bots', 'housekeeper.yaml'), 'utf8');
  assert.match(saved, /^# set workspace: below$/m);
  assert.equal(rig.declared('housekeeper').scope.workspace, 'beta');
});
test('add: the flag overrides the workspace a file names', () => {
  const rig = addRig();
  const r = rig.add([join(root, 'templates', 'bots', 'housekeeper.yaml'), '--workspace', 'alpha']);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(rig.declared('housekeeper').scope.workspace, 'alpha');
});

// ---- b163: the owner's set-workspace: one value changes, the file is checked before it is written ----
// the registry names alpha and beta; the bot's own folder is the test's; a refusal writes nothing
const withBot = (text) => {
  const rig = addRig();
  mkdirSync(join(rig.dir, 'bots'), { recursive: true });
  writeFileSync(join(rig.dir, 'bots', 'housekeeper.yaml'), text);
  const set = (args) => spawnSync(process.execPath, [join(root, 'tools', 'bots', 'cli.mjs'), 'set-workspace', ...args], { encoding: 'utf8', env: rig.env });
  return { ...rig, set, file: join(rig.dir, 'bots', 'housekeeper.yaml') };
};
const DECLARED = `# the housekeeper, kept by hand
id: housekeeper
about: Reads every repo
enabled: true # on since the spring
scope:
  kind: box
  # the workspace is the one it bills
  workspace: alpha   # billed here
watches: {repos: [all]}
run: {mode: heartbeat, every_minutes: 30}
may: read
cap: {per_run_usd: 0.1, per_day_usd: 0.3}
results: {to: report}
instructions: look at every repo
`;
test('set-workspace: changes only the workspace value, comments and the enabled line stay byte for byte', () => {
  const w = withBot(DECLARED);
  const r = w.set(['housekeeper', 'beta']);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(readFileSync(w.file, 'utf8'), DECLARED.replace('  workspace: alpha   # billed here', '  workspace: beta   # billed here'));
});
test('set-workspace: a bot that is off stays off, and a JSON-style declaration keeps its quotes', () => {
  const off = DECLARED.replace('enabled: true', 'enabled: false');
  const w = withBot(off);
  assert.equal(w.set(['housekeeper', 'beta']).status, 0);
  const text = readFileSync(w.file, 'utf8');
  assert.match(text, /^enabled: false/m);
  assert.equal(JSON.parse(execFileSync('yq', ['-c', '.', w.file], { encoding: 'utf8' })).scope.workspace, 'beta');
  const json = JSON.stringify({ id: 'housekeeper', about: 'x', enabled: true, scope: { kind: 'box', workspace: 'alpha' }, watches: { repos: ['all'] }, run: { mode: 'heartbeat', every_minutes: 30 }, may: 'read', cap: { per_run_usd: 0.1, per_day_usd: 0.3 }, results: { to: 'report' }, instructions: 'look' }, null, 2) + '\n';
  const j = withBot(json);
  assert.equal(j.set(['housekeeper', 'beta']).status, 0);
  assert.equal(readFileSync(j.file, 'utf8'), json.replace('"workspace": "alpha"', '"workspace": "beta"'));
});
test('set-workspace: an unregistered workspace is refused, the registered ones named, and the file is untouched', () => {
  const w = withBot(DECLARED);
  const r = w.set(['housekeeper', 'gamma']);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /gamma/);
  assert.match(r.stderr, /alpha, beta|beta, alpha/);
  assert.equal(readFileSync(w.file, 'utf8'), DECLARED);
});
test('set-workspace: a bad workspace name is refused by the same check add applies', () => {
  const w = withBot(DECLARED);
  const r = w.set(['housekeeper', 'bad name']);
  assert.equal(r.status, 1);
  assert.equal(readFileSync(w.file, 'utf8'), DECLARED);
});
test('set-workspace: an unknown bot is refused, and nothing is created', () => {
  const w = withBot(DECLARED);
  const r = w.set(['no-such-bot', 'beta']);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /no bot 'no-such-bot'/);
  assert.equal(existsSync(join(w.dir, 'bots', 'no-such-bot.yaml')), false);
});
test('set-workspace: a bot whose run is in progress is refused until the run ends', () => {
  const w = withBot(DECLARED);
  const stateDir = join(w.dir, 'state', 'housekeeper');
  mkdirSync(stateDir, { recursive: true });
  const release = tryLock(join(stateDir, '.round.lock'));
  assert.ok(release, 'the test holds the round lock as a run would');
  try {
    const r = w.set(['housekeeper', 'beta']);
    assert.equal(r.status, 1);
    assert.match(r.stderr, /running|in progress/);
    assert.equal(readFileSync(w.file, 'utf8'), DECLARED);
  } finally { release(); }
  assert.equal(w.set(['housekeeper', 'beta']).status, 0);
});
test('set-workspace: the shipped template\'s own scope line, flow style with its comment, changes its one value', () => {
  const template = readFileSync(join(root, 'templates', 'bots', 'housekeeper.yaml'), 'utf8');
  const w = withBot(template);
  assert.equal(w.set(['housekeeper', 'beta']).status, 0);
  assert.equal(readFileSync(w.file, 'utf8'), template.replace('workspace: my-workspace}', 'workspace: beta}'));
});
test('set-workspace: wrong arguments are refused with the usage', () => {
  const w = withBot(DECLARED);
  assert.equal(w.set(['housekeeper']).status, 1);
  assert.equal(w.set(['housekeeper', 'beta', 'extra']).status, 1);
  assert.equal(readFileSync(w.file, 'utf8'), DECLARED);
});
test('list: a bot whose workspace the registry does not name is said so, and one it names is not', () => {
  const unknown = withBot(DECLARED.replace('workspace: alpha   # billed here', 'workspace: gamma   # billed here'));
  const row = (w) => JSON.parse(spawnSync(process.execPath, [join(root, 'tools', 'bots', 'cli.mjs'), 'list', '--json'], { encoding: 'utf8', env: w.env }).stdout)
    .find((r) => r.id === 'housekeeper');
  assert.equal(row(unknown).workspace_known, false);
  const known = withBot(DECLARED);
  assert.equal(row(known).workspace_known, true);
});
