// What a bot reads and when it runs (b163, host slice 2): the housekeeper's live readers (liveChecks), the PR events
// the box notes once per transition (prwatch.mjs), and the read-only view of a bot's folder (readStore). Fake cel and
// host answers, real git where branches are read; nothing reaches a forge. Stand-in names throughout.
import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync, spawnSync } from 'node:child_process';
import { liveChecks, watchedRepos } from '../tools/bots/readers.mjs';
import { transitions, watchPrs, watchingBots, loadBots } from '../tools/bots/prwatch.mjs';
import { openStore, readStore } from '../tools/bots/store.mjs';
import { emit, since } from '../tools/bots/events.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
// THE SCRATCH FOLDERS THIS FILE MAKES ARE REMOVED WHEN IT ENDS (see tests/bots.test.mjs).
const made = [];
after(() => { for (const d of made) rmSync(d, { recursive: true, force: true }); });
const tmp = () => { const d = mkdtempSync(join(tmpdir(), 'cel-test-botsreaders-')); made.push(d); return d; };
const cleanEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('GIT_')));
const DAY = 86400000;
const NOW = Date.parse('2026-12-20T12:00:00Z');
const ago = (days) => new Date(NOW - days * DAY).toISOString();
const git = (cwd, args, env = {}) => execFileSync('git', args, { cwd, encoding: 'utf8', env: { ...cleanEnv, GIT_CONFIG_GLOBAL: '/dev/null', GIT_AUTHOR_NAME: 'a', GIT_AUTHOR_EMAIL: 'a@example.invalid', GIT_COMMITTER_NAME: 'a', GIT_COMMITTER_EMAIL: 'a@example.invalid', ...env } }).trim();

// a checkout whose origin has main, a branch idle for 30 days, one idle for 20 days with an open PR, and a fresh one
const checkout = () => {
  const d = tmp();
  const seed = join(d, 'seed'); mkdirSync(seed);
  const at = (days) => ({ GIT_AUTHOR_DATE: ago(days), GIT_COMMITTER_DATE: ago(days) });
  git(seed, ['init', '-q', '-b', 'main']);
  writeFileSync(join(seed, 'a'), '1'); git(seed, ['add', '-A']); git(seed, ['commit', '-q', '-m', 'one'], at(40));
  for (const [b, days] of [['old-idea', 30], ['in-review', 20], ['fresh', 1]]) {
    git(seed, ['checkout', '-q', '-b', b, 'main']); writeFileSync(join(seed, b), b); git(seed, ['add', '-A']); git(seed, ['commit', '-q', '-m', b], at(days));
  }
  git(seed, ['checkout', '-q', 'main']);
  git(d, ['clone', '-q', '--bare', seed, join(d, 'origin.git')]);
  git(d, ['clone', '-q', join(d, 'origin.git'), join(d, 'widget')]);
  return join(d, 'widget');
};

// the host as host.sh answers: two workspaces
const hostOf = (dirs = {}) => {
  const calls = [];
  const ws = {
    alpha: { name: 'alpha', repos: [{ name: 'widget', dir: dirs.widget || '/nonexistent/widget', default_branch: 'main', origin: 'o', read_only: false, pr: 'required' }, { name: 'gizmo', dir: '/nonexistent/gizmo', default_branch: 'main', origin: 'o', read_only: false, pr: 'required' }], product_repos: [] },
    beta: { name: 'beta', repos: [{ name: 'tool', dir: '/nonexistent/tool', default_branch: null, origin: 'o', read_only: false, pr: 'required' }], product_repos: [] },
  };
  const products = { alpha: { widget: 'widget', gizmo: 'gadgets' }, beta: { tool: 'tool' } };
  const host = async (verb, ...a) => {
    calls.push([verb, ...a]);
    if (verb === 'workspaces') return Object.keys(ws);
    if (verb === 'workspace') return ws[a[0]];
    if (verb === 'products') return products[a[0]];
    throw new Error(`no host verb ${verb}`);
  };
  return { host, calls };
};

// cel's read verbs, answered from fixtures, every call kept
const celOf = (answers = {}) => {
  const calls = [];
  const cel = async (args) => {
    calls.push(args);
    const key = `${args[0]} ${args[1]} ${args[2] || ''}`.trim();
    const a = answers[key] ?? answers[`${args[0]} ${args[1]}`];
    if (a instanceof Error) throw a;
    if (typeof a === 'function') return a(args);
    if (a === undefined) return args[0] === 'decide' ? '' : '[]';
    return typeof a === 'string' ? a : JSON.stringify(a);
  };
  return { cel, calls };
};

const boxBot = { id: 'housekeeper', enabled: true, scope: { kind: 'box', workspace: 'alpha' }, watches: { repos: ['all'] }, run: { mode: 'heartbeat', every_minutes: 60 }, may: 'read', cap: { per_run_usd: 0.05, per_day_usd: 0.5 }, results: { to: 'report' }, check: 'housekeeper' };

// ---- the housekeeper's live readers ------------------------------------------------------------------------------
test('r1 liveChecks is a synchronous factory: the housekeeper reads PRs, branches, main CI and the owner\'s cards through cel', async () => {
  const widget = checkout();
  const { host } = hostOf({ widget });
  const { cel, calls } = celOf({
    'pr list widget': [{ number: 7, title: 'Idle one', updated_at: ago(3), draft: false, head_ref: 'in-review' }, { number: 8, title: 'Draft', updated_at: ago(9), draft: true, head_ref: 'x' }, { number: 9, title: 'Busy', updated_at: ago(0.5), draft: false, head_ref: 'y' }],
    'ci list widget': [{ id: 3, workflow: 'tests', state: 'failure', branch: 'main' }, { id: 2, workflow: 'tests', state: 'success', branch: 'main' }, { id: 1, workflow: 'lint', state: 'success', branch: 'main' }],
    'decide list': [JSON.stringify({ id: '11', title: 'Pick a name', age_secs: 3 * 86400 }), JSON.stringify({ id: '12', title: 'New one', age_secs: 3600 })].join('\n'),
  });
  const checks = liveChecks(boxBot, { host, cel, now: () => NOW });
  assert.equal(typeof checks.housekeeper, 'function');
  assert.ok(!(checks instanceof Promise));
  const found = await checks.housekeeper();
  assert.deepEqual(found.map((f) => f.id), [
    'branch-stale:alpha/widget:old-idea',
    'card-old:11',
    'main-red:alpha/widget',
    'pr-idle:alpha/widget#7',
  ]);
  // every cel call is a read verb
  for (const a of calls) assert.ok(['pr list', 'ci list', 'decide list'].includes(`${a[0]} ${a[1]}`), a.join(' '));
  assert.ok(calls.some((a) => a[0] === 'ci' && a.includes('--branch') && a[a.indexOf('--branch') + 1] === 'main'));
});

test('r1 bot.params set the thresholds', async () => {
  const widget = checkout();
  const { host } = hostOf({ widget });
  const { cel } = celOf({ 'pr list widget': [{ number: 7, title: 'Idle one', updated_at: ago(3), draft: false, head_ref: 'in-review' }] });
  const found = await liveChecks({ ...boxBot, watches: { repos: ['widget'] }, params: { idle_pr_days: 5, stale_branch_days: 40 } }, { host, cel, now: () => NOW }).housekeeper();
  assert.deepEqual(found, []);
});

test('r2 which repos a bot reads: a box bot every workspace, others their own; by name, by product, or all', async () => {
  const { host } = hostOf();
  const names = async (bot) => (await watchedRepos(bot, host)).map((r) => `${r.ws}/${r.repo}`);
  assert.deepEqual(await names(boxBot), ['alpha/widget', 'alpha/gizmo', 'beta/tool']);
  assert.deepEqual(await names({ ...boxBot, scope: { kind: 'workspace', workspace: 'alpha' } }), ['alpha/widget', 'alpha/gizmo']);
  assert.deepEqual(await names({ ...boxBot, watches: { repos: ['tool'] } }), ['beta/tool']);
  assert.deepEqual(await names({ ...boxBot, scope: { kind: 'workspace', workspace: 'alpha' }, watches: { products: ['gadgets'] } }), ['alpha/gizmo']);
  assert.deepEqual(await names({ ...boxBot, scope: { kind: 'product', workspace: 'alpha', product: 'gadgets' }, watches: { urls: ['https://example.invalid'] } }), ['alpha/gizmo']);
  const [w] = await watchedRepos({ ...boxBot, watches: { repos: ['widget'] } }, host);
  assert.deepEqual(w, { ws: 'alpha', repo: 'widget', product: 'widget', default_branch: 'main', dir: '/nonexistent/widget', origin: 'o' });
});

test('r3 main CI: the latest run of each workflow on the default branch', async () => {
  const { host } = hostOf();
  const bot = { ...boxBot, check: 'housekeeper', watches: { repos: ['widget', 'tool'] } };
  const ci = async (runs) => {
    const { cel } = celOf({ 'ci list widget': runs, 'ci list tool': () => { throw new Error('tool has no default branch: no CI is read'); } });
    const found = await liveChecks(bot, { host, cel, git: async () => '', now: () => NOW }).housekeeper();
    return found.some((f) => f.id === 'main-red:alpha/widget');
  };
  assert.equal(await ci([{ workflow: 'tests', state: 'failure' }]), true);
  assert.equal(await ci([{ workflow: 'tests', state: 'success' }, { workflow: 'tests', state: 'failure' }]), false, 'a later green run clears an older red one');
  assert.equal(await ci([{ workflow: 'lint', state: 'success' }, { workflow: 'tests', state: 'failure' }]), true, 'one workflow red is main red');
  assert.equal(await ci([{ workflow: 'tests', state: 'running' }, { workflow: 'tests', state: 'failure' }]), false, 'a run in progress is not yet red');
  assert.equal(await ci([]), false);
});

test('r4 a reader that cannot read fails the check, naming the repo - never a quiet empty answer', async () => {
  const widget = checkout();
  const { host } = hostOf({ widget });
  const { cel } = celOf({ 'pr list widget': new Error('forge: no token') });
  await assert.rejects(liveChecks({ ...boxBot, watches: { repos: ['widget'] } }, { host, cel, now: () => NOW }).housekeeper(), /alpha\/widget: .*no token/);
});

test('r5 host.sh workspaces and products: the registry and workspace.yaml, as cel reads them', () => {
  const d = tmp();
  const wsdir = join(d, 'alpha'); mkdirSync(join(wsdir, 'repos'), { recursive: true });
  writeFileSync(join(wsdir, 'workspace.yaml'), 'name: alpha\nrepos:\n  - {name: widget}\n  - {name: vendor}\n  - {name: loose}\nproducts:\n  - {name: gadgets, repos: [widget, vendor]}\n');
  const reg = join(d, 'registry.yaml');
  writeFileSync(reg, `workspaces:\n  alpha:\n    path: ${wsdir}\n  beta:\n    path: ${wsdir}\n`);
  const run = (...a) => spawnSync('/bin/bash', [join(root, 'tools', 'bots', 'host.sh'), ...a], { env: { ...cleanEnv, CEL_REGISTRY: reg, XDG_DATA_HOME: join(d, 'data'), HOME: d }, encoding: 'utf8' });
  const w = run('workspaces');
  assert.equal(w.status, 0, w.stderr);
  assert.deepEqual(JSON.parse(w.stdout), ['alpha', 'beta']);
  const p = run('products', 'alpha');
  assert.equal(p.status, 0, p.stderr);
  assert.deepEqual(JSON.parse(p.stdout), { widget: 'gadgets', vendor: 'gadgets', loose: 'loose' });
  assert.match(run('products', 'nope').stderr, /'nope' is not in the registry/);
});

// ---- PR events, once per transition ------------------------------------------------------------------------------
// the forge dates a PR's opening and merge; `now`-relative, as the looks below are
const fresh = ago(0.001);
const strip = (after) => Object.fromEntries(Object.entries(after).map(([n, o]) => [n, { state: o.state, head: o.head }]));

test('e1 transitions: a first look seeds silently; then opened, updated, merged, each once', () => {
  const pr = (number, state, head, x = {}) => ({ number, state, head_sha: head, created_at: fresh, ...(state === 'merged' ? { merged_at: fresh } : {}), ...x });
  const go = (seeded, before, listed) => transitions({ seeded, before, listed, last: NOW - 60000, now: NOW });
  const t0 = go(false, {}, [pr(1, 'open', 'a'), pr(2, 'merged', 'b')]);
  assert.deepEqual(t0.events, []);
  assert.deepEqual(strip(t0.after), { 1: { state: 'open', head: 'a' }, 2: { state: 'merged', head: 'b' } });
  const t1 = go(true, t0.after, [pr(1, 'open', 'a'), pr(3, 'open', 'c')]);
  assert.deepEqual(t1.events, [{ event: 'pr_opened', pr: '3' }]);
  const t2 = go(true, t1.after, [pr(1, 'open', 'a2'), pr(3, 'open', 'c')]);
  assert.deepEqual(t2.events, [{ event: 'pr_updated', pr: '1' }]);
  const t3 = go(true, t2.after, [pr(1, 'merged', 'a2'), pr(3, 'closed', 'c')]);
  assert.deepEqual(t3.events, [{ event: 'pr_merged', pr: '1' }]);
  assert.deepEqual(go(true, t3.after, [pr(1, 'merged', 'a2'), pr(3, 'closed', 'c')]).events, [], 'the same state again is no transition');
  assert.deepEqual(go(true, t3.after, [pr(3, 'open', 'c')]).events, [{ event: 'pr_opened', pr: '3' }], 'reopened');
  assert.deepEqual(go(true, {}, [pr(4, 'merged', 'd')]).events, [{ event: 'pr_opened', pr: '4' }, { event: 'pr_merged', pr: '4' }], 'opened and merged between two looks');
  assert.deepEqual(go(true, {}, [pr(5, 'closed', 'e')]).events, []);
  // an open PR the listing no longer shows (untouched for days) is kept, and so are closed and merged ones (e8)
  const kept = go(true, { 1: { state: 'open', head: 'a' }, 2: { state: 'merged', head: 'b', seen: ago(1) } }, []).after;
  assert.deepEqual(strip(kept), { 1: { state: 'open', head: 'a' }, 2: { state: 'merged', head: 'b' } });
});

test('e8 a merged PR is remembered: untouched for days, then listed again by a comment, it is no transition', () => {
  const merged = { number: 5, state: 'merged', head_sha: 'a', created_at: ago(1), merged_at: ago(0.5) };
  const go = (before, listed, at) => transitions({ seeded: true, before, listed, last: at - 60000, now: at });
  let t = go({ 5: { state: 'open', head: 'a', seen: ago(1) } }, [merged], NOW);
  assert.deepEqual(t.events, [{ event: 'pr_merged', pr: '5' }]);
  t = go(t.after, [], NOW + 3 * DAY);
  assert.ok('5' in t.after, 'a merged PR the listing no longer shows is kept');
  t = go(t.after, [merged], NOW + 10 * DAY);
  assert.deepEqual(t.events, [], 'listed again, merged as before: nothing');
  const closed = go({ 6: { state: 'closed', head: 'b', seen: ago(3) } }, [{ number: 6, state: 'closed', head_sha: 'b', created_at: ago(9) }], NOW);
  assert.deepEqual(closed.events, []);
  // unlisted for 30 days it is let go; a touch after that is still no news - its opening and merge are long past
  t = go(t.after, [], NOW + 45 * DAY);
  assert.equal('5' in t.after, false);
  t = go(t.after, [merged], NOW + 50 * DAY);
  assert.deepEqual(t.events, []);
});

test('e9 a PR first seen after the fact is no news: only an opening or merge dated after the last look is noted', () => {
  const go = (listed) => transitions({ seeded: true, before: {}, listed, last: NOW - 60000, now: NOW }).events;
  assert.deepEqual(go([{ number: 7, state: 'merged', head_sha: 'a', created_at: ago(40), merged_at: ago(35) }]), [], 'merged long ago, touched now');
  assert.deepEqual(go([{ number: 8, state: 'closed', head_sha: 'b', created_at: ago(40) }]), []);
  assert.deepEqual(go([{ number: 9, state: 'open', head_sha: 'c', created_at: ago(20) }]), [], 'open for weeks, never touched in the window before');
  assert.deepEqual(go([{ number: 10, state: 'merged', head_sha: 'd', created_at: ago(3), merged_at: fresh }]), [{ event: 'pr_merged', pr: '10' }], 'opened long ago, merged just now');
  assert.deepEqual(go([{ number: 11, state: 'open', head_sha: 'e', created_at: fresh }]), [{ event: 'pr_opened', pr: '11' }]);
  assert.deepEqual(go([{ number: 12, state: 'open', head_sha: 'f' }]), [], 'no date from the forge: not guessed');
  // with no last look on record (a ledger from before), the listing's own window is the line
  assert.deepEqual(transitions({ seeded: true, before: {}, listed: [{ number: 13, state: 'open', head_sha: 'g', created_at: ago(1) }], now: NOW }).events, [{ event: 'pr_opened', pr: '13' }]);
});

const trig = { id: 'reviewer', enabled: true, scope: { kind: 'product', workspace: 'alpha', product: 'widget' }, watches: { repos: ['widget'] }, run: { mode: 'triggered', on: ['pr_opened', 'pr_merged', 'pr_updated'] }, may: 'read', cap: { per_run_usd: 0.05, per_day_usd: 0.5 }, results: { to: 'report' }, instructions: 'look' };
// a forge whose window listing for widget is the next of a script on each look; its open listing (a repo's first
// look) answers `open`
const forgeOf = (lists, open = []) => {
  const looks = []; const opens = [];
  const { cel } = celOf({
    'pr list widget': (args) => { if (args[3] === 'open') { opens.push(args); return JSON.stringify(open); } looks.push(args); return JSON.stringify(lists.shift() || []); },
    'pr list gizmo': () => { looks.push(['gizmo']); return '[]'; },
  });
  return { cel, looks, opens };
};
const recs = (r) => since(r, 0).events.map(({ at, n, ...e }) => { assert.match(at, /^\d{4}-\d\d-\d\dT.*Z$/); return e; });

test('e10 a busy repo: the look reads its whole two-day window; past what one listing holds, it says so', async () => {
  const r = tmp();
  const { host } = hostOf();
  const many = Array.from({ length: 1000 }, (_, i) => ({ number: i + 1, state: 'open', head_sha: 'x', created_at: fresh }));
  const { cel, looks } = forgeOf([[], many]);
  const deps = { host, cel, now: () => NOW };
  await watchPrs({ root: r, bots: [trig], deps });
  const out = await watchPrs({ root: r, bots: [trig], deps });
  assert.equal(looks[1][looks[1].indexOf('--limit') + 1], '1000');
  assert.equal(recs(r).length, 1000);
  assert.deepEqual(out.errors, ['alpha/widget: 1000 PRs changed since 2026-12-18, all one listing holds - a transition past them may not be noted']);
});

test('e11 a repo\'s first look records every open PR, however long untouched: a later push to one is its pr_updated', async () => {
  const r = tmp();
  const { host } = hostOf();
  const old = { number: 3, state: 'open', head_sha: 'a', created_at: ago(60) };
  const { cel, opens } = forgeOf([[], [{ ...old, head_sha: 'b' }], []], [old]);
  const deps = { host, cel, now: () => NOW };
  for (let i = 0; i < 3; i++) await watchPrs({ root: r, bots: [trig], deps });
  assert.equal(opens.length, 1, 'the open listing is read on the first look only');
  assert.deepEqual(recs(r).map((e) => [e.event, e.pr]), [['pr_updated', '3']]);
  assert.deepEqual(JSON.parse(readFileSync(join(r, 'prs.json'), 'utf8')).repos['alpha/widget'].prs['3'].state, 'open', 'an open PR is kept while unlisted');
});

test('e2 the box notes each PR transition once, with workspace, repo, pr and product, and nothing on a look that finds none', async () => {
  const r = tmp();
  const { host } = hostOf();
  const open = { number: 12, state: 'open', head_sha: 'aaa', created_at: fresh };
  const { cel, looks } = forgeOf([[], [open], [open], [{ ...open, head_sha: 'bbb' }], [{ ...open, head_sha: 'bbb', state: 'merged' }], [{ ...open, head_sha: 'bbb', state: 'merged' }]]);
  const deps = { host, cel, now: () => NOW };
  for (let i = 0; i < 6; i++) await watchPrs({ root: r, bots: [trig], deps });
  assert.deepEqual(recs(r), [
    { event: 'pr_opened', workspace: 'alpha', repo: 'widget', pr: '12', product: 'widget' },
    { event: 'pr_updated', workspace: 'alpha', repo: 'widget', pr: '12', product: 'widget' },
    { event: 'pr_merged', workspace: 'alpha', repo: 'widget', pr: '12', product: 'widget' },
  ]);
  assert.equal(looks.length, 6);
  const a = looks[0];
  assert.deepEqual([a[0], a[1], a[2], a[3]], ['pr', 'list', 'widget', 'all']);
  assert.equal(a[a.indexOf('--workspace') + 1], 'alpha');
  assert.equal(a[a.indexOf('--since') + 1], '2026-12-18');
  // no payload: a record says which PR changed, nothing of it
  const raw = readFileSync(join(r, 'events.jsonl'), 'utf8');
  assert.ok(!raw.includes('aaa') && !raw.includes('bbb'));
});

test('e3 no bot waits for PR events: the forge is not asked at all', async () => {
  const r = tmp();
  const { host, calls } = hostOf();
  const { cel, looks } = forgeOf([[]]);
  const off = [{ ...trig, enabled: false }, { ...trig, id: 'other', run: { mode: 'triggered', on: ['release'] } }, boxBot];
  assert.deepEqual(watchingBots(off), []);
  const out = await watchPrs({ root: r, bots: off, deps: { host, cel, now: () => NOW } });
  assert.equal(out.watched, 0);
  assert.equal(looks.length + calls.length, 0);
  assert.equal(existsSync(join(r, 'events.jsonl')), false);
});

test('e4 a transition already noted is not noted again: after a look cut off before it saved, or another producer\'s record', async () => {
  const r = tmp();
  const { host } = hostOf();
  const open = { number: 5, state: 'open', head_sha: 'a', created_at: fresh };
  const { cel } = forgeOf([[], [open], [open], [{ ...open, state: 'merged' }]]);
  const deps = { host, cel, now: () => NOW };
  await watchPrs({ root: r, bots: [trig], deps });
  const ledger = readFileSync(join(r, 'prs.json'), 'utf8');
  await watchPrs({ root: r, bots: [trig], deps });
  // the look emitted, then its ledger was lost (cut off before it saved): the next look finds the same transition
  writeFileSync(join(r, 'prs.json'), ledger);
  await watchPrs({ root: r, bots: [trig], deps });
  assert.deepEqual(recs(r).map((e) => e.event), ['pr_opened']);
  // a trusted hook noted the merge first (cel bots event): the look does not add a second record
  emit(r, { event: 'pr_merged', workspace: 'alpha', repo: 'widget', pr: '5', product: 'widget' });
  await watchPrs({ root: r, bots: [trig], deps });
  assert.deepEqual(recs(r).map((e) => e.event), ['pr_opened', 'pr_merged']);
});

test('e5 a repo the forge cannot list is said and left as it was; the others are looked at', async () => {
  const r = tmp();
  const { host } = hostOf();
  const bot = { ...trig, scope: { kind: 'workspace', workspace: 'alpha' }, watches: { repos: ['all'] } };
  let fail = true;
  const { cel } = celOf({ 'pr list widget': () => { if (fail) throw new Error('forge: refused'); return JSON.stringify([{ number: 1, state: 'open', head_sha: 'a' }]); }, 'pr list gizmo': () => JSON.stringify([{ number: 2, state: 'open', head_sha: 'b' }]) });
  const deps = { host, cel, now: () => NOW };
  const out = await watchPrs({ root: r, bots: [bot], deps });
  assert.deepEqual(out.errors.map((e) => e.slice(0, 20)), ['alpha/widget: forge:']);
  const ledger = JSON.parse(readFileSync(join(r, 'prs.json'), 'utf8'));
  assert.deepEqual(Object.keys(ledger.repos), ['alpha/gizmo']);
  fail = false;
  await watchPrs({ root: r, bots: [bot], deps });
  assert.deepEqual(recs(r), [], 'widget is seeded on its first good look, not flooded');
});

test('e6 a second look while one runs exits busy and asks nothing', async () => {
  const r = tmp();
  mkdirSync(join(r, '.prwatch.lock'), { recursive: true });
  writeFileSync(join(r, '.prwatch.lock', 'pid'), String(process.pid));
  const { host, calls } = hostOf();
  const { cel, looks } = forgeOf([[]]);
  const out = await watchPrs({ root: r, bots: [trig], deps: { host, cel, now: () => NOW } });
  assert.equal(out.busy, true);
  assert.equal(looks.length + calls.length, 0);
  // a lock left by a pass that is gone is taken over
  writeFileSync(join(r, '.prwatch.lock', 'pid'), '999999999');
  assert.equal((await watchPrs({ root: r, bots: [trig], deps: { host, cel, now: () => NOW } })).busy, undefined);
});

test('e7 the bots it reads are the declared, valid ones', () => {
  const d = tmp();
  writeFileSync(join(d, 'reviewer.yaml'), 'id: reviewer\nenabled: true\nscope: {kind: product, workspace: alpha, product: widget}\nwatches: {repos: [widget]}\nrun: {mode: triggered, on: [pr_opened]}\nmay: read\ncap: {per_run_usd: 0.05, per_day_usd: 0.5}\nresults: {to: report}\ninstructions: look\n');
  writeFileSync(join(d, 'broken.yaml'), 'id: broken\nrun: {mode: triggered, on: [pr_opened]}\n');
  writeFileSync(join(d, 'misnamed.yaml'), readFileSync(join(d, 'reviewer.yaml'), 'utf8'));
  writeFileSync(join(d, 'notes.txt'), 'not a bot');
  assert.deepEqual(loadBots(d).map((b) => b.id), ['reviewer']);
  assert.deepEqual(loadBots(join(d, 'none')), []);
});

// ---- the read-only view of a bot's folder ------------------------------------------------------------------------
test('s1 readStore: state, memory and reports newest first, read without writing anything', () => {
  const r = tmp();
  const s = openStore(r, 'look');
  s.update((st) => { st.fingerprint = 'f'; st.runs.push({ at: 'x', outcome: 'reported' }); });
  s.memory();
  s.writeReport('2026-12-19T10:00:00.000Z', 'older');
  s.writeReport('2026-12-20T10:00:00.000Z', 'newer');
  const before = JSON.stringify(readdirSync(join(r, 'look'), { recursive: true }).sort());
  const got = readStore(r, 'look');
  assert.equal(got.state.fingerprint, 'f');
  assert.match(got.memory, /# look - memory/);
  assert.deepEqual(got.reports, ['2026-12-20T10-00-00-000Z.md', '2026-12-19T10-00-00-000Z.md']);
  assert.equal(JSON.stringify(readdirSync(join(r, 'look'), { recursive: true }).sort()), before);
});

test('s2 readStore: null for a bot with no folder or a name that is no bot\'s - and no folder is made', () => {
  const r = tmp();
  for (const id of ['nobody', '../etc', '_box', '.stage', '', 'Upper']) assert.equal(readStore(r, id), null, id);
  assert.deepEqual(readdirSync(r), []);
  assert.equal(readStore(join(r, 'missing-root'), 'nobody'), null);
  assert.equal(existsSync(join(r, 'missing-root')), false);
});

test('s3 readStore: a fresh folder reads as empty; a state that cannot be read is said, not taken for an empty one', () => {
  const r = tmp();
  mkdirSync(join(r, 'fresh'));
  assert.deepEqual(readStore(r, 'fresh'), { state: { stopped: false, days: {}, fingerprint: null, runs: [] }, memory: null, reports: [] });
  assert.equal(existsSync(join(r, 'fresh', 'reports')), false);
  const s = openStore(r, 'torn'); s.stop(true);
  writeFileSync(join(r, 'torn', 'state.json'), '{"stopped": tru');
  assert.throws(() => readStore(r, 'torn'), (e) => e.code === 'STATE_UNREADABLE');
  rmSync(r, { recursive: true, force: true });
});
