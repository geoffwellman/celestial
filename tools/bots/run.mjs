// ONE ROUND OF A BOT (docs/bots.md). The runtime (an agent session) and the
// gateway (what a session has spent) are handed in, so the same code runs
// live and under a test with fakes.
//
//   runtime.start(spec) -> { id, done: Promise<{ report?, findings? }>, stop(reason) }
//     a FRESH session each round: spec carries the bot's instructions, its
//     memory file, the workspace account pool it bills, its model, the most it
//     may spend this round, and `guard(action)` - the only way it reaches past
//     its own folder
//   gateway.spent(sessionId) -> USD the session has spent so far
//   sinks.report(bot, text, at) / sinks.propose(bot, items) / sinks.card(bot, text) / sinks.notice(bot, text)
//   checks[bot.check]() -> [{ id, text }]  a built-in check's findings, read first
import { createHash } from 'node:crypto';
import { authorize, grantsOf } from './guard.mjs';
import { dayOf } from './store.mjs';

const fingerprintOf = (findings) => createHash('sha256').update(findings.map((f) => f.id || f.text).sort().join('\n')).digest('hex');
import { join } from 'node:path';
import { tryLock } from './lock.mjs';
const money = (n) => `$${n.toFixed(2)}`;

export const runBot = async args => {
  const release = tryLock(join(args.store.dir, '.round.lock'));
  if (!release) return { outcome: 'busy', spent: 0, said: 'the last round has not ended' };
  try {
    // The caller read the declaration before this lock, perhaps a long round of another bot ago: read it again now, so a
    // workspace the owner changed meanwhile (cel bot set-workspace takes this lock) is the one this round runs in and bills.
    const { reread, services, ...rest } = args;
    const bot = reread ? reread(args.bot) : args.bot;
    if (!bot) return { outcome: 'stopped', spent: 0, said: 'its declaration was turned off, removed or made invalid before it ran' };
    return await round({ ...rest, ...(services ? services(bot, args.store) : {}), bot });
  } finally { release(); }
};

const round = async ({ bot, store, runtime, gateway, sinks = {}, checks = {}, trigger = 'manual', events = [], now = () => Date.now(), sleep = (ms) => new Promise((r) => setTimeout(r, ms)), pollMs = 1000 }) => {
  const at = new Date(now()).toISOString();
  const day = dayOf(now());
  let reserved = 0;
  const rec = (r) => {
    const row = { at, trigger, spent: 0, ...r, ended: new Date(now()).toISOString() };
    store.update((s) => {
      s.runs.push(row); if (s.runs.length > store.RUNS_KEPT) s.runs.splice(0, s.runs.length - store.RUNS_KEPT);
      if (reserved || row.spent) {
        const d = s.days[day] || (s.days[day] = { spent: 0 });
        d.spent = Math.round((d.spent - reserved + row.spent) * 1e6) / 1e6;
      }
    });
    return row;
  };

  // a state file that cannot be read may hold the owner's stop: no round runs
  // on it and nothing is written over it
  try { store.state(); } catch (e) { return { at, trigger, outcome: 'failed', spent: 0, said: `state unreadable: ${e.message}` }; }

  // the owner's stop holds against every way of running, a run by hand included
  if (store.state().stopped) return rec({ outcome: 'stopped', said: 'the owner stopped this bot' });
  if (trigger !== 'manual' && bot.enabled !== true) return rec({ outcome: 'off', said: 'this bot is turned off' });

  const spentToday = store.spentOn(day);
  const daily = bot.cap.per_day_usd;
  if (spentToday >= daily) {
    const first = !((store.state().days[day] || {}).capSaid);
    const said = `reached its daily cap (${money(spentToday)} of ${money(daily)}); it runs no more today`;
    if (first) {
      if (sinks.notice) await sinks.notice(bot, `${bot.id} ${said}.`);
      store.update((s) => { const d = s.days[day] || (s.days[day] = { spent: 0 }); d.capSaid = true; });
    }
    return rec({ outcome: 'daily-cap', said, ...(first ? { noticed: true } : {}) });
  }

  let spent = 0;
  try {
    // a built-in check reads first: nothing new means no session and no spend
    let facts = null;
    if (bot.check) {
      const read = checks[bot.check];
      if (!read) return rec({ outcome: 'failed', said: `no check named '${bot.check}' on this box` });
      try { facts = await read(); } catch (e) { return rec({ outcome: 'failed', said: `the check could not read: ${e.message}` }); }
      const fp = fingerprintOf(facts);
      if (fp === store.state().fingerprint) return rec({ outcome: 'unchanged', findings: facts.length });
      if (facts.length === 0 && store.state().fingerprint === null) { store.update((s) => { s.fingerprint = fp; }); return rec({ outcome: 'unchanged', findings: 0 }); }
    }

    const runCap = Math.round(Math.min(bot.cap.per_run_usd, daily - spentToday) * 1e6) / 1e6;
    const spec = {
      bot: bot.id, fresh: true, instructions: bot.instructions || '', memoryPath: store.memoryPath, memory: store.memory(),
      pool: bot.scope.workspace, model: bot.model || 'cheapest', maxUsd: runCap,
      watches: bot.watches, grants: grantsOf(bot), facts, scope: bot.scope, events,
      guard: (action, productRepos = bot.product_repos) => authorize({ ...bot, product_repos: productRepos }, action),
    };
    // Reserve the maximum before the first billable request. A crash cannot
    // give the next session back money that might already have been spent.
    const before = store.update(s => {
      if (s.stopped) return;
      const d = s.days[day] || (s.days[day] = { spent: 0 });
      d.spent = Math.round((d.spent + runCap) * 1e6) / 1e6;
      reserved = runCap;
    });
    if (before.stopped) return rec({ outcome: 'stopped', said: 'the owner stopped it' });
    let session;
    try { session = await runtime.start(spec); } catch (e) { return rec({ outcome: 'failed', said: `could not start: ${e.message}` }); }

    // watch what it spends and the owner's stop while it works
    let ended = false; let why = null; let meterError;
    const meter = async () => {
      const value = await gateway.spent(session.id);
      if (!Number.isFinite(value) || value < spent) throw new Error('invalid gateway spend');
      spent = value;
    };
    const watch = (async () => {
      while (!ended) {
        await sleep(pollMs);
        if (ended) break;
        if (store.state().stopped) { why = 'stopped'; await session.stop('owner'); break; }
        await meter();
        if (spent >= runCap) { why = 'capped'; await session.stop('cap'); break; }
      }
    })().catch(async e => {
      meterError = e;
      await session.stop('error');
    });
    let out; let err = null;
    try { out = await session.done; } catch (e) { err = e; }
    ended = true; await watch;
    try { await meter(); } catch (e) { spent = Math.max(spent, reserved); throw e; }
    if (meterError) throw meterError;
    if (store.state().stopped) why = 'stopped';
    // The broker can refuse the next request before the meter hits the cap.
    if (!why && (err?.code === 'cap' || spent >= runCap)) why = 'capped';

    if (why === 'stopped') return rec({ outcome: 'stopped', spent, said: 'the owner stopped it mid-round' });
    if (why === 'capped') return rec({ outcome: 'capped', spent, said: `stopped at its cap for a round (${money(runCap)})` });
    if (err) return rec({ outcome: 'failed', spent, said: err.message });

    // report only what changed since the last round that reported
    const findings = facts || (out && out.findings) || [];
    const fp = !facts && !findings.length && out?.report ? fingerprintOf([{ text: out.report }]) : fingerprintOf(findings);
    if (fp === store.state().fingerprint) return rec({ outcome: 'unchanged', spent, findings: findings.length });
    const text = (out && out.report) || findings.map((f) => `- ${f.text || f.id}`).join('\n') || 'nothing to report';
    const sent = await deliver({ bot, text, findings, sinks, at });
    if (sent.refused) return rec({ outcome: 'refused', spent, said: sent.refused });
    store.update((s) => { s.fingerprint = fp; });
    return rec({ outcome: 'reported', spent, findings: findings.length, reported: sent.ref });
  } catch (e) { return rec({ outcome: 'failed', spent, said: e.message }); }
};

const deliver = async ({ bot, text, findings, sinks, at }) => {
  const to = bot.results.to;
  if (to === 'report') {
    const g = authorize(bot, { kind: 'report.write' }); if (!g.allow) return { refused: g.why };
    return { ref: await sinks.report(bot, text, at) };
  }
  if (to === 'card') {
    const g = authorize(bot, { kind: 'card.ask' }); if (!g.allow) return { refused: g.why };
    return { ref: await sinks.card(bot, text) };
  }
  const g = authorize(bot, { kind: 'backlog.propose', product: bot.scope.product, route: 'lead', status: 'proposed' });
  if (!g.allow) return { refused: g.why };
  return { ref: await sinks.propose(bot, findings.map((f) => ({ title: f.text || f.id, status: 'proposed' }))) };
};

// A heartbeat bot: the next round starts `every_minutes` after the last one ENDS,
// never while it runs, and never once the owner has stopped it.
export const heartbeat = async ({ bot, store, round, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), rounds = Infinity }) => {
  for (let n = 0; n < rounds; n++) {
    if (store.state().stopped) return n;
    await round();
    await sleep(bot.run.every_minutes * 60000);
  }
  return rounds;
};
