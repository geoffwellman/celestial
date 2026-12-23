// One steward pass. A bad declaration's state or a broken reader must not
// stop unrelated bots. Manual runs share runBot's per-bot lock with this pass.
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { openStore, dayOf } from './store.mjs';
import { runBot } from './run.mjs';
import { dueNow } from './schedule.mjs';
import { since } from './events.mjs';
import { tryLock } from './lock.mjs';

export const tick = async ({ bots, root, services, reread, runtime, gateway, sinks, checks, now = Date.now, sleep, pollMs }) => {
  mkdirSync(root, { recursive: true });
  const release = tryLock(join(root, '.pass.lock'));
  if (!release) return [{ outcome: 'busy', said: 'another pass is running' }];
  const out = [];
  try {
    for (const bot of bots) {
      if (bot.enabled !== true) continue;
      try {
        const store = openStore(root, bot.id);
        const st = store.state(); const t = now(); const day = dayOf(t);
        const exhausted = store.spentOn(day) >= bot.cap.per_day_usd;
        if (st.stopped || (exhausted && st.days[day]?.capSaid)) continue;
        const seen = bot.run.mode === 'triggered' ? since(root, st.eventsSeen || 0) : null;
        // A triggered bot may have no further events today. Surface its cap
        // on the next pass without waiting for an event or consuming one.
        const due = exhausted ? { trigger: 'daily-cap' } : dueNow({ bot, state: st, events: seen?.events, now: t });
        if (!due) {
          if (seen && seen.total > (st.eventsSeen || 0)) store.update(s => { s.eventsSeen = seen.total; });
          continue;
        }
        const adapters = services ? { services } : { runtime, gateway, sinks, checks };
        const row = await runBot({ bot, store, reread, ...adapters, trigger: due.trigger, events: due.events, now, sleep, pollMs });
        if (!['busy', 'stopped', 'daily-cap'].includes(row.outcome)) {
          if (due.firedAt != null) store.update(s => { s.lastScheduled = due.firedAt; });
          if (seen && row.outcome !== 'failed') store.update(s => { s.eventsSeen = seen.total; });
        }
        out.push({ id: bot.id, trigger: due.trigger, outcome: row.outcome, said: row.said });
      } catch (e) { out.push({ id: bot.id, outcome: 'failed', said: e.message }); }
    }
  } finally { release(); }
  return out;
};
