// ONE PASS OVER THE BOTS (the box's steward runs `cel bot tick` every minute). For each
// enabled bot the owner has not stopped: is a round due (schedule.mjs)? then run it
// (run.mjs), one at a time, and keep its place. Everything live is handed in.
import { mkdirSync, rmSync, existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { openStore, dayOf } from './store.mjs';
import { runBot } from './run.mjs';
import { dueNow } from './schedule.mjs';
import { since } from './events.mjs';

// two passes never overlap: a lock folder holding the pid, taken over when that pid is gone
const lock = (root) => {
  const dir = join(root, '.tick.lock');
  const take = () => { mkdirSync(dir); writeFileSync(join(dir, 'pid'), String(process.pid)); return true; };
  try { return take() ? () => rmSync(dir, { recursive: true, force: true }) : null; } catch {
    let pid = 0; try { pid = Number(readFileSync(join(dir, 'pid'), 'utf8')); } catch { /* none */ }
    let alive = false; try { if (pid) { process.kill(pid, 0); alive = true; } } catch { /* gone */ }
    if (alive) return null;
    rmSync(dir, { recursive: true, force: true });
    try { return take() ? () => rmSync(dir, { recursive: true, force: true }) : null; } catch { return null; }
  }
};

export const tick = async ({ bots, root, runtime, gateway, sinks, checks, now = () => Date.now(), sleep, pollMs }) => {
  mkdirSync(root, { recursive: true });
  const release = lock(root);
  if (!release) return [{ outcome: 'busy', said: 'another pass is running' }];
  const out = [];
  try {
    const t = now();
    for (const bot of bots) {
      if (bot.enabled !== true) continue;
      const store = openStore(root, bot.id);
      const st = store.state();
      if (st.stopped) continue;
      // past its daily cap and already said so: nothing to run or to record until tomorrow
      const day = dayOf(t);
      if (store.spentOn(day) >= bot.cap.per_day_usd && (st.days[day] || {}).capSaid) continue;
      const seen = since(root, st.eventsSeen || 0);
      const due = dueNow({ bot, state: st, events: bot.run.mode === 'triggered' ? seen.events : [], now: t });
      if (!due) continue;
      if (due.firedAt) store.update((s) => { s.lastScheduled = due.firedAt; });
      if (bot.run.mode === 'triggered') store.update((s) => { s.eventsSeen = seen.total; });
      const row = await runBot({ bot, store, runtime, gateway, sinks, checks, trigger: due.trigger, now, ...(sleep ? { sleep } : {}), ...(pollMs ? { pollMs } : {}) });
      out.push({ id: bot.id, trigger: due.trigger, outcome: row.outcome });
    }
  } finally { release(); }
  return out;
};
