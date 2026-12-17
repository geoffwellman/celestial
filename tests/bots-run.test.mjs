// Bots that RUN (b163): when a bot is due (schedule, heartbeat, events), one pass over the
// bots with a fake runtime, the owner's verbs through the real `cel bot`, and the guard a
// session is handed. Stand-in names throughout.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, readdirSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import { validateBot } from '../tools/bots/config.mjs';
import { openStore } from '../tools/bots/store.mjs';
import { cronMatches, cronLatest, cronNext, dueNow } from '../tools/bots/schedule.mjs';
import { emit } from '../tools/bots/events.mjs';
import { tick } from '../tools/bots/tick.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const tmp = () => mkdtempSync(join(tmpdir(), 'botsrun-'));
const MIN = 60000;
const at = (y, mo, d, h, mi) => new Date(y, mo - 1, d, h, mi).getTime();
const base = {
  id: 'widget-watch', about: 'a stand-in', enabled: true, scope: { kind: 'box' }, watches: { repos: ['all'] },
  run: { mode: 'heartbeat', every_minutes: 30 }, may: 'read', cap: { per_run_usd: 0.1, per_day_usd: 0.3 },
  results: { to: 'report' }, instructions: 'look',
};

// ---- a2: when a bot is due ----
test('a2 cron: fields, steps, ranges, lists and the day-of-month or weekday rule', () => {
  assert.ok(cronMatches('0 7 * * *', at(2026, 12, 17, 7, 0)));
  assert.ok(!cronMatches('0 7 * * *', at(2026, 12, 17, 7, 1)));
  assert.ok(cronMatches('*/15 6-18 * * 1-5', at(2026, 12, 17, 9, 45))); // a Thursday
  assert.ok(!cronMatches('*/15 6-18 * * 1-5', at(2026, 12, 19, 9, 45))); // a Saturday
  assert.ok(cronMatches('0 0 1 * 0', at(2026, 12, 20, 0, 0))); // the 1st OR a Sunday
  assert.ok(cronMatches('0 0 * * 7', at(2026, 12, 20, 0, 0))); // 7 is Sunday too
  assert.equal(cronNext('30 8 * * *', at(2026, 12, 17, 9, 0)), at(2026, 12, 18, 8, 30));
});
test('a2 a scheduled bot is due at its cron minute, once, and a missed minute is caught up once', () => {
  const bot = { ...base, run: { mode: 'scheduled', cron: '0 7 * * *' } };
  const before = dueNow({ bot, state: {}, now: at(2026, 12, 17, 6, 59) });
  assert.equal(before, null);
  const due = dueNow({ bot, state: {}, now: at(2026, 12, 17, 7, 0) + 5000 });
  assert.equal(due.trigger, 'schedule'); assert.equal(due.firedAt, at(2026, 12, 17, 7, 0));
  // already run for that minute: not again
  assert.equal(dueNow({ bot, state: { lastScheduled: due.firedAt }, now: at(2026, 12, 17, 7, 0) + 30000 }), null);
  // the box was down at 07:00 and is back at 09:10: one round, not many
  const late = dueNow({ bot, state: { lastScheduled: at(2026, 12, 16, 7, 0) }, now: at(2026, 12, 17, 9, 10) });
  assert.equal(late.firedAt, at(2026, 12, 17, 7, 0));
  // a bot just turned on does not run for a minute long past
  assert.equal(dueNow({ bot, state: {}, now: at(2026, 12, 17, 9, 10) }), null);
});
test('a2 a heartbeat bot is due every N minutes after the last round ENDED', () => {
  const bot = { ...base, run: { mode: 'heartbeat', every_minutes: 60 } };
  const t = at(2026, 12, 17, 10, 0);
  assert.equal(dueNow({ bot, state: {}, now: t }).trigger, 'heartbeat'); // never ran
  const state = { runs: [{ at: new Date(t - 90 * MIN).toISOString(), ended: new Date(t - 20 * MIN).toISOString(), outcome: 'reported' }] };
  assert.equal(dueNow({ bot, state, now: t }), null); // started 90 minutes ago but ended 20 ago
  assert.equal(dueNow({ bot, state, now: t + 40 * MIN }).trigger, 'heartbeat');
});
test('a2 a triggered bot is due on the events it waits for, and only those', () => {
  const bot = { ...base, run: { mode: 'triggered', on: ['pr_opened', 'pr_updated', 'pr_merged'] } };
  assert.deepEqual(validateBot(bot), []);
  assert.equal(dueNow({ bot, state: {}, events: [{ event: 'release' }], now: 1 }), null);
  const due = dueNow({ bot, state: {}, events: [{ event: 'release' }, { event: 'pr_merged', repo: 'widget' }], now: 1 });
  assert.equal(due.trigger, 'event:pr_merged'); assert.equal(due.events.length, 1);
});

// ---- a tick: one pass over the bots, with a fake runtime ----
const rig = (script) => {
  const stateDir = tmp(); const specs = []; const spend = new Map(); const sent = [];
  const runtime = { start: async (spec) => { const id = `s${specs.length}`; specs.push(spec); spend.set(id, 0.01); return { id, done: Promise.resolve(script ? script(spec) : { report: `page ${specs.length}`, findings: [{ id: `f${specs.length}`, text: 'a finding' }] }), stop: async () => {} }; } };
  const gateway = { spent: async (id) => spend.get(id) || 0 };
  const sinks = { report: async (b, t, a) => { sent.push(['report', b.id, t]); return 'page'; }, notice: async (b, t) => sent.push(['notice', b.id, t]), card: async () => 'card', propose: async () => 'lead' };
  return { stateDir, specs, sent, run: (bots, now) => tick({ bots, root: stateDir, runtime, gateway, sinks, now: () => now, sleep: async () => {}, pollMs: 1 }) };
};
test('a2 a tick runs a scheduled bot at its minute and not twice in it', async () => {
  const r = rig();
  const bot = { ...base, run: { mode: 'scheduled', cron: '0 7 * * *' } };
  assert.deepEqual(await r.run([bot], at(2026, 12, 17, 6, 59)), []);
  const first = await r.run([bot], at(2026, 12, 17, 7, 0) + 1000);
  assert.deepEqual(first.map((x) => [x.id, x.trigger, x.outcome]), [['widget-watch', 'schedule', 'reported']]);
  assert.deepEqual(await r.run([bot], at(2026, 12, 17, 7, 0) + 40000), []);
  assert.equal(r.specs.length, 1);
});
test('a2 a tick starts the next heartbeat round only after the last ends and its wait', async () => {
  const r = rig();
  const bot = { ...base, run: { mode: 'heartbeat', every_minutes: 30 } };
  const t = at(2026, 12, 17, 10, 0);
  assert.equal((await r.run([bot], t)).length, 1);
  assert.equal((await r.run([bot], t + 10 * MIN)).length, 0);
  assert.equal((await r.run([bot], t + 31 * MIN)).length, 1);
  assert.equal(r.specs.length, 2);
});
test('a2 a tick runs a triggered bot once per event it waits for, each bot seeing each event once', async () => {
  const r = rig();
  const a = { ...base, id: 'pr-watch', run: { mode: 'triggered', on: ['pr_opened'] } };
  const b = { ...base, id: 'release-watch', run: { mode: 'triggered', on: ['release'] } };
  const t = at(2026, 12, 17, 10, 0);
  assert.deepEqual(await r.run([a, b], t), []);
  emit(r.stateDir, { event: 'pr_opened', repo: 'widget', pr: '3' }, t);
  assert.deepEqual((await r.run([a, b], t + MIN)).map((x) => [x.id, x.trigger]), [['pr-watch', 'event:pr_opened']]);
  assert.deepEqual(await r.run([a, b], t + 2 * MIN), []); // the same event is not run again
  emit(r.stateDir, { event: 'release' }, t);
  assert.deepEqual((await r.run([a, b], t + 3 * MIN)).map((x) => x.id), ['release-watch']);
});
test('a1 a tick leaves a bot the owner stopped, and one that is off, alone', async () => {
  const r = rig();
  const t = at(2026, 12, 17, 10, 0);
  openStore(r.stateDir, 'widget-watch').stop(true);
  assert.deepEqual(await r.run([base, { ...base, id: 'gadget-watch', enabled: false }], t), []);
  assert.equal(r.specs.length, 0);
});
test('a1 a bot past its daily cap runs no more that day, says so once, and a tick then does nothing for it', async () => {
  const r = rig();
  const bot = { ...base, run: { mode: 'heartbeat', every_minutes: 1 }, cap: { per_run_usd: 0.1, per_day_usd: 0.3 } };
  const t = at(2026, 12, 17, 10, 0);
  openStore(r.stateDir, bot.id).update((s) => { s.days['2026-12-17'] = { spent: 0.3 }; });
  const first = await r.run([bot], t);
  assert.equal(first[0].outcome, 'daily-cap');
  assert.deepEqual(await r.run([bot], t + 5 * MIN), []);
  assert.equal(r.sent.filter((x) => x[0] === 'notice').length, 1);
  assert.equal(r.specs.length, 0);
  assert.equal(openStore(r.stateDir, bot.id).state().runs.length, 1);
});
test('a tick never overlaps another pass', async () => {
  const r = rig();
  const t = at(2026, 12, 17, 10, 0);
  const pass = r.run([base], t); const second = await r.run([base], t);
  assert.equal(second[0].outcome, 'busy');
  await pass;
});

// ---- a5: the owner's verbs, through the real cel ----
const world = () => {
  const bots = tmp(); const state = tmp();
  const env = { ...process.env, CEL_ROOT: root, CEL_BOTS_DIR: bots, CEL_BOTS_STATE_DIR: state, CEL_ROLE: '', CEL_ROLE_FILE: '' };
  delete env.CEL_BOT_SESSION_CMD;
  const cel = (args, extra = {}, input) => spawnSync(join(root, 'bin/cel'), ['bot', ...args], { encoding: 'utf8', env: { ...env, ...extra }, input });
  return { bots, state, cel };
};
test('a5 add copies a template in, off; refuses one that exists, one that is not valid, and one that is not there', () => {
  const w = world();
  const ok = w.cel(['add', 'housekeeper']);
  assert.equal(ok.status, 0, ok.stdout + ok.stderr);
  const text = readFileSync(join(w.bots, 'housekeeper.yaml'), 'utf8');
  assert.match(text, /^enabled: false$/m); assert.match(text, /# Housekeeper: a small bot/); // comments kept
  const again = w.cel(['add', 'housekeeper']);
  assert.equal(again.status, 1); assert.match(again.stderr, /already exists/);
  assert.equal(w.cel(['add', 'no-such-template']).status, 1);
  const badFile = join(tmp(), 'bad.yaml'); writeFileSync(badFile, 'id: bad\nrun: {mode: heartbeat}\n');
  const bad = w.cel(['add', badFile]);
  assert.equal(bad.status, 1); assert.match(bad.stderr, /not a valid bot/);
  assert.ok(!existsSync(join(w.bots, 'bad.yaml')));
  // under another id
  assert.equal(w.cel(['add', 'housekeeper', '--id', 'tidy']).status, 0);
  assert.match(readFileSync(join(w.bots, 'tidy.yaml'), 'utf8'), /^id: tidy$/m);
});
test('a5 enable and disable change the file and the owner\'s stop; an invalid bot is refused and left as it was', () => {
  const w = world();
  assert.equal(w.cel(['add', 'housekeeper']).status, 0);
  const f = join(w.bots, 'housekeeper.yaml');
  assert.equal(w.cel(['enable', 'housekeeper']).status, 0);
  assert.match(readFileSync(f, 'utf8'), /^enabled: true$/m);
  assert.equal(openStore(w.state, 'housekeeper').state().stopped, false);
  assert.equal(w.cel(['disable', 'housekeeper']).status, 0);
  assert.match(readFileSync(f, 'utf8'), /^enabled: false$/m);
  assert.equal(openStore(w.state, 'housekeeper').state().stopped, true);
  // an invalid bot: nothing is written
  const broken = readFileSync(f, 'utf8').replace('every_minutes: 60', 'every_minutes: 0');
  writeFileSync(f, broken);
  const r = w.cel(['enable', 'housekeeper']);
  assert.equal(r.status, 1); assert.match(r.stderr, /run\.every_minutes/);
  assert.equal(readFileSync(f, 'utf8'), broken);
  assert.equal(w.cel(['enable', 'no-such-bot']).status, 1);
  assert.equal(w.cel(['enable', '../etc']).status, 1);
});
test('a5 an agent is refused every owner verb, before anything is read or written', () => {
  const w = world();
  assert.equal(w.cel(['add', 'housekeeper']).status, 0);
  const f = join(w.bots, 'housekeeper.yaml'); const before = readFileSync(f, 'utf8');
  for (const verb of [['enable', 'housekeeper'], ['disable', 'housekeeper'], ['run', 'housekeeper'], ['add', 'docs']]) {
    const r = w.cel(verb, { CEL_ROLE: 'solo' });
    assert.equal(r.status, 1, verb.join(' ')); assert.match(r.stdout + r.stderr, /only the owner/, verb.join(' '));
  }
  assert.equal(readFileSync(f, 'utf8'), before);
  assert.ok(!existsSync(join(w.bots, 'docs.yaml')));
  assert.equal(openStore(w.state, 'housekeeper').state().stopped, false);
});
test('a5 run once now: a session command runs a round, its page and spend are kept, and the owner\'s stop holds', () => {
  const w = world();
  const script = join(tmp(), 'session.sh');
  writeFileSync(script, '#!/bin/sh\nprintf "0.02\\n" >> "$CEL_BOT_SPENT_FILE"\nprintf \'{"report":"all is well at %s","findings":[{"id":"a","text":"one"}]}\\n\' "$CEL_BOT_POOL"\n'); chmodSync(script, 0o755);
  const file = join(w.bots, 'widget-watch.yaml');
  writeFileSync(file, JSON.stringify({ ...base, enabled: false, scope: { kind: 'workspace', workspace: 'alpha' } }));
  const noCmd = w.cel(['run', 'widget-watch']);
  assert.equal(noCmd.status, 1); assert.match(noCmd.stdout, /no session command/);
  const r = w.cel(['run', 'widget-watch'], { CEL_BOT_SESSION_CMD: script });
  assert.equal(r.status, 0, r.stdout + r.stderr); assert.match(r.stdout, /reported/);
  const dir = join(w.state, 'widget-watch', 'reports');
  assert.match(readFileSync(join(dir, readdirSync(dir)[0]), 'utf8'), /all is well at alpha/); // billed to its workspace's pool
  assert.ok(openStore(w.state, 'widget-watch').spentOn(new Date().toISOString().slice(0, 10)) > 0);
  openStore(w.state, 'widget-watch').stop(true);
  const stopped = w.cel(['run', 'widget-watch'], { CEL_BOT_SESSION_CMD: script });
  assert.equal(stopped.status, 1); assert.match(stopped.stdout, /stopped/);
});
test('a2 cel bot event notes an event, and refuses a name that is not one', () => {
  const w = world();
  assert.equal(w.cel(['event', 'pr_opened', '--repo', 'widget', '--pr', '3']).status, 0);
  assert.match(readFileSync(join(w.state, 'events.jsonl'), 'utf8'), /"event":"pr_opened","repo":"widget","pr":"3"/);
  assert.equal(w.cel(['event', 'lunch']).status, 1);
});

// ---- a3: what a bot may do is enforced where a session reaches it ----
test('a3 the guard a session calls refuses what the bot may not do, with its reason, and allows what it may', () => {
  const w = world();
  const put = (o) => writeFileSync(join(w.bots, `${o.id}.yaml`), JSON.stringify(o));
  put({ ...base, id: 'reader' });
  put({ ...base, id: 'proposer', may: 'propose', scope: { kind: 'product', workspace: 'alpha', product: 'bundle' }, results: { to: 'backlog' } });
  put({ ...base, id: 'builder', may: 'pr', scope: { kind: 'product', workspace: 'alpha', product: 'bundle' }, results: { to: 'report' } });
  const ask = (id, a) => w.cel(['guard', id], {}, JSON.stringify(a));
  assert.equal(ask('reader', { kind: 'repo.read', repo: 'widget' }).status, 0);
  for (const a of [{ kind: 'repo.write', repo: 'widget', branch: 'b', default_branch: 'main' }, { kind: 'pr.open', repo: 'widget', branch: 'b', base: 'main' }, { kind: 'backlog.propose', product: 'bundle', route: 'lead', status: 'proposed' }]) {
    const r = ask('reader', a); assert.equal(r.status, 1, a.kind); assert.match(r.stderr, /refused: this bot may only read and report/);
  }
  assert.equal(ask('proposer', { kind: 'backlog.propose', product: 'bundle', route: 'lead', status: 'proposed' }).status, 0);
  assert.match(ask('proposer', { kind: 'backlog.propose', product: 'bundle', route: 'lead', status: 'ready' }).stderr, /only proposed items/);
  assert.match(ask('proposer', { kind: 'pr.open', repo: 'widget', branch: 'b', base: 'main' }).stderr, /cannot open a PR/);
  assert.equal(ask('builder', { kind: 'pr.open', repo: 'widget', branch: 'bot/tidy', base: 'main' }).status, 0);
  assert.match(ask('builder', { kind: 'repo.write', repo: 'widget', branch: 'main', default_branch: 'main' }).stderr, /never to the default branch/);
  assert.match(ask('builder', { kind: 'pr.merge' }).stderr, /never does this/);
});
