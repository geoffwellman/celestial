// THE EVENTS A TRIGGERED BOT WAITS FOR: one JSON line each in <bots state>/events.jsonl,
// written by `cel bot event` (the box's hooks and the steward call it), read by the
// tick. A bot keeps its own place in the line count, so each event reaches each bot once.
import { appendFileSync, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

export const emit = (root, e, now = Date.now()) => appendFileSync(join(root, 'events.jsonl'), `${JSON.stringify({ at: new Date(now).toISOString(), ...e })}\n`);
// -> { total, events: [{ n, event, ... }] } after position `after`
export const since = (root, after = 0) => {
  const f = join(root, 'events.jsonl');
  const lines = existsSync(f) ? readFileSync(f, 'utf8').split('\n').filter(Boolean) : [];
  const events = [];
  lines.forEach((l, i) => { if (i >= after) { try { events.push({ n: i + 1, ...JSON.parse(l) }); } catch { /* a torn line is skipped */ } } });
  return { total: lines.length, events };
};
